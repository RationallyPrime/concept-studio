# Compare the native H3 INT8 worker with the cockpit

[The standalone command](h3_int8.py) takes saved local jobs, one at a time. It has no server or download client. Run all commands from the repository root. Use a fresh private output directory outside Git for each invocation. Graphs, traces, clips, logs and manifests contain private material.

## Native Serverless queue

The [native handler](h3_serverless.py) accepts one Ref2VA beat on a single RTX 5090. This is a separate queue. The Studio client selects this route separately from the 96 GB BF16 route. The native worker runs without ComfyUI. The [first screening](#25-december-2026--5090-serverless-screening) predates the client changes. Use [the image recipe](NATIVE-H3-IMAGE.md) to reproduce its Python environment and both DeCo head layouts.

Use a private queue template with the pinned image, read-only access to [the public, licence-gated cache](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-int8), and no additional volume. Attach the exact model revision in the handler as the RunPod model reference. Follow the [model licence](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-int8/blob/main/LICENSE) when selecting locations and serving requests. The separate deployment uses Iceland and Norway, CUDA 13 or later, one GPU, zero minimum and one maximum worker, a five-second idle limit and an 1,800-second execution limit. Keep credentials and queue IDs out of the repository.

Before dispatch, check the image digest, actual pool membership, worker limits and cache revision. Check the upstream LFS digests and sizes once at publication. At startup the handler checks the pinned inventory, sizes and available blob addresses. The model loaders are the first readers of weight bytes. The 40.43 GB snapshot lives on host storage. The 32 GB card loads stages in turn and releases them between stages.

Submit one asynchronous `/run` request. Retain its ticket and drain `/stream` alongside `/status` until completion and an empty stream. A status response alone cannot reconstruct the movie.

- Use the existing `input.graph` and `input.assets` fields. Supply the four pinned model names, one take, Full 30-step, Sol enabled, no adapters and one or eight attention groups for ordinary production jobs. A direct description needs its two audio sections. A compiled reference prompt needs all six sections.
- The [existing transport](../scripts/render_serverless.py) handles staged assets and SHA-256 checks. A small compiled pack can also use a `.references.safetensors` asset with `zlib` (Base64 of the compressed file), `bytes` and `sha256` of the original bytes. The compressed path allows up to 64 MiB uncompressed per file. Check the size of the full serialized request before sending. Keep packs, prompts and results private.
- Set `input.retain_latent` to true for a matching `source.h3latent` archive. Use compiled packs for pictures in retained takes. Validate the chunk counts, byte lengths and SHA-256 of both outputs, the movie digest in the archive and both decoded streams. Record time to the playable movie separately from the rest of the transfer.
- Omit `input.reuse` to calculate every block on all 30 steps. Set it to `true` only for a full ER SDE take without a speed adapter. All 30 steps still run. On twelve of them, from the thirteenth on, the first six and last six transformer blocks are calculated and the middle 38 add what they added on the last complete step. The receipt lists those steps under `reuse`. Studio sends `true` for every full 30-step take on the 5090. See [the comparison](#reusing-the-middle-blocks--1-january-2027).
- Inspect `stats.native` for hardware, per-step dispatch, timing, allocated and reserved CUDA memory, and sampled whole-device use by stage at 100 ms intervals. A sampled peak can miss short allocations. Check that compiled packs skipped input VAE work. Qwen still processes their vision pixels.

### Comparing one worker with two

The [queue handler](h3_serverless.py) runs the whole shot when `H3_ROLE` is omitted. [Studio](../../app/docs/SERVERLESS-RENDER.md#native-sequences-and-rerolls) uses this role for standalone misses, the separate encoder and renderer for sequences, and the renderer alone for a matching prepared shot. Signed-in users can reuse the preparation from the first standalone shot. In that case the combined role accepts the same temporary upload ticket and returns an upload receipt alongside the movie. The deployed Studio queues use the same inventory and image. The [next worker build](NATIVE-H3-IMAGE.md#separate-model-caches) keeps the shared model identity and pins a different inventory for each role. Keep zero minimum workers, a single maximum worker per queue and a private read token.

1. Submit the same one-beat graph and compiled picture RefPacks to `H3_ROLE=encoder` on a 4090 or 5090. For a cloud handoff, the client asks the Hub for a short-lived Xet upload ticket for a private dataset. Pass only `input.conditioning_upload` with `token` and `expires` (Unix seconds). Keep the ticket out of receipts, logs and saved requests. The general Hub write token stays on the client. The [encoder](h3_conditioning.py) uploads the file directly to Xet. It streams an upload receipt under `uploaded` with `path`, `size` and `sha256`, followed by statistics. There must be no file chunks. Without a ticket the original stream returns the complete private file to the client for comparison.
2. The client commits an LFS pointer to the uploaded digest and size in the same private dataset. Check the committed SHA-256 and length against the receipt. The client sends the same graph and assets to `H3_ROLE=renderer` on a 5090, adding `input.conditioning` with the immutable commit `url`, `bytes` and `sha256`. The renderer reads the file directly from the Hub and checks digest, dimensions, values and binding to the model, shot and references. A reroll may change the seed, seed offset and output run name. Changing the prompt or selected media requires new conditioning.
3. Check `stats.native.cache_hits` on a repeat. The encoder can retain Qwen. The renderer retains the transformer and drops the decoders. Confirm actual hits and worker identity before attributing a saving to residency. Count both GPU bills, the stream, the upload and the renderer download. A host-cached snapshot alone does not guarantee a GPU cache hit.
4. For a sequence, begin encoding the next approved shot after the current rendering ticket is accepted. Preserve cut order. Measure from the first submission to the final playable movie and retain receipts for every take. Delete only temporary transfers after verification. Keep ordinary source packs and any material required by saved takes intact.

### Comparing sampling speed

The baseline uses all 30 steps. Keep the other graph fields, seed, reference bytes, guidance and frame clock fixed. For the shorter ER SDE test change node 49 to `Custom` and set `preset.steps` to 16 with `er_sde` and `sgm_uniform`. For Pika Flex replace node 49's preset fields with the exact [Pika Flex 6-step choice](../../app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json). Preserve the two connections. This uses LCM and the six prescribed sigma intervals. The [adapter loader](h3_speed.py) downloads only the named [release pin](../images/render/weights.txt) on first use and verifies the SHA-256 before loading. Count that first transfer. Run Full again on the same worker to check the adapter leaves the base intact. Do not combine either comparison with residual reuse.

Check dispatch and audio as well as the pictures. With the six-picture control, the expected counts for dense DeCo and sparse Sol are 7 and 23 at 30 steps, 4 and 12 at 16 steps and 1 and 5 with Pika Flex. A faster render alone does not establish equivalent picture or sound. For supported 124-frame shots up to 1,032,192 pixels (768 × 1344) the app also accepts the exact Pika preset and explicit Custom 16-step ER SDE with SGM Uniform. Pika Flex [has been timed there](#five-seconds-at-1-mp--1-january-2027). Custom 16 was timed only at 716,800 pixels. Other adapters and speed settings retain the established route.

### Production routing checks · 25 December 2026

[Studio](../../app/Sources/ConceptStudio/Production/NativeH3Shot.swift) selects a route before the render review. The app uses the combined worker on a 5090 for supported requests. The role-specific queues below are a separate transfer experiment. The combined worker and the split renderer used the same image digest. The encoder later received a separate [direct-upload build](NATIVE-H3-IMAGE.md).

All rows returned 24 fps video and 32 kHz stereo, compiled from the same six-picture set. Each had 4,200 reference tokens. The Swift submission included Studio's shared style field. The other controls retain the earlier prompt and seed. The first two rows used the same worker image under the private and public names respectively. All five- and ten-second 0.72 MP runs used one head group. The 15-second run used eight. At 768 × 1344, use one group for 124 frames and eight for 243. The MP4 can be playable while the worker is still streaming the latent.

| Case | Pixels | Frames | Execution s | Playable s | Peak GiB |
| --- | --- | ---: | ---: | ---: | ---: |
| Swift submission · 30 | 640 × 1120 | 124 | 189.18 | 203.98 | 24.70 |
| Production queue · 30 | 640 × 1120 | 124 | 185.27 | 203.16 | 24.70 |
| Custom · 16 | 640 × 1120 | 124 | 115.02 | 121.62 | 24.70 |
| Pika Flex · 6 including first adapter fetch | 640 × 1120 | 124 | 77.22 | 80.99 | 26.54 |
| Pika Flex · 6 on repeat | 640 × 1120 | 124 | 75.64 | 79.93 | 26.54 |
| Full · 30 | 640 × 1120 | 243 | 338.28 | 352.47 | 27.75 |
| Full · 30 | 640 × 1120 | 362 | 525.41 | 525.53 | 28.01 |
| Full · 30 | 768 × 1344 | 124 | 245.12 | 250.03 | 26.58 |
| Full · 30 | 768 × 1344 | 243 | 513.11 | 510.16 | 28.11 |
| Full · 30 · capacity test only | 768 × 1344 | 362 | 883.15 | 890.81 | 31.055 |

The 362-frame high-grid test used eight attention groups. The device reported 31.36 GiB available to CUDA and 310 MiB free at peak. The take finished, so [Automatic’s memory rule](H3-GPU-SELECTION.md#the-rule-studio-uses) allows it since January 2027. Only the portrait higher grid was screened in December.

The 16-step shot sampled for 75.50 seconds. Pika Flex sampled for 31.07 and 31.09 seconds. The six-step version changed movement and the sound of water. Keep Full 30 as the default. One shot cannot establish visual or audio equivalence.

#### Five seconds at 1 MP · 1 January 2027

Without RefPacks, on one worker of the combined Studio queue at 1344 × 768 and 124 frames. Studio prepared the requests and they were sent directly to the queue. A first job warmed the worker. Only the speed preset changed between the two rows.

| Case | Execution s | Sampling s | Loading s | Peak GiB |
| --- | ---: | ---: | ---: | ---: |
| Full · 30, warm | 159.05 | 111.5 | 26.3 | 24.90 |
| Pika Flex · 6, warm | 70.41 | 25.8 | 27.6 | 26.60 |

The same length and size with six pictures (4,200 reference tokens), 768 × 1344, another prompt, on one worker. The first request waited 155.77 s for the worker to start.

| Case | Execution s | Sampling s | Loading s | Peak GiB |
| --- | ---: | ---: | ---: | ---: |
| Full · 30, first on the worker | 251.56 | 192.7 | 41.4 | 26.07 |
| Full · 30 on repeat | 231.25 | 187.7 | 26.6 | 26.05 |
| Pika Flex · 6 including adapter fetch | 86.28 | 41.2 | 28.3 | 27.69 |
| Pika Flex · 6 on repeat | 90.63 | 41.2 | 26.6 | 27.87 |

Loading is the sum of the text encoder, transformer and both VAEs. The combined worker releases each stage, so a warm request still reads them again from the host. Saving took 8.6 s on the last request and about 2 s on the others. Execution came to 659.73 s, about $0.35 at $1.89 an hour, excluding startup and idle time.

#### Takes the memory rule allowed · 1 January 2027

These went to the PRO before [the memory rule](H3-GPU-SELECTION.md#the-rule-studio-uses). They ran one after another on one 5090, sent directly to the queue.

| Case | Size | Frames | Groups | Execution s | Sampling s | Estimated GiB | Peak GiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Pika Flex · 6, no RefPacks | 1344 × 768 | 243 | 8 | 129.59 | 69.6 | 28.9 | 28.58 |
| Pika Flex · 6, no RefPacks | 1120 × 640 | 362 | 8 | 126.86 | 73.4 | 29.2 | 29.18 |
| Full · 30, four pictures and two voices | 1120 × 640 | 243 | 1 | 249.68 | 205.5 | 27.1 | 26.77 |

All three movies decode in full. Nobody has judged the pictures or the voices yet.

#### Reusing the middle blocks · 1 January 2027

Same shots, seeds and prompts on one RTX 5090 Serverless queue at 1344 × 768, without RefPacks except where noted. Every take runs 30 ER SDE steps. Models were already in the worker’s system memory except where noted.

| Take | All blocks, s | Sampling s | Twelve reused steps, s | Sampling s |
| --- | ---: | ---: | ---: | ---: |
| Garage, two people talking, 5 s | 139–144 | 124–127 | 88 | 81 |
| Garage, 10 s | 325 | 311 | 257 | 244 |
| Cello, 15 s | 619–630, first take on the worker | 551–559 | 464 | 444 |
| Boat with six RefPack pictures, 768 × 1344, 5 s | 225–246 | 188–193 | 211, first take on the worker | 147 |

The 10 and 15 second reused takes ran on cards 9% and 6% slower than their originals. The owner compared the 5 and 10 second pairs at full size with sound and found them functionally identical. They are not identical frame for frame, and neither are two complete takes from one seed.

| Against the original | Full repeat | Twelve reused steps |
| --- | ---: | ---: |
| Garage 5 s, luma distance | 23.8 dB | 23.6 dB |
| Cello 5 s, luma distance | 27.1 dB | 25.6 dB |
| Garage 10 s, luma distance | 28.0 dB | 27.4 dB |
| Garage 10 s, fine detail (original 55.1) | 52.9 | 53.1 |
| Cello 5 s, median pitch difference | 1.8 cents | 4.5 cents |
| Cello 15 s, luma distance | not run | 26.4 dB |
| Boat with RefPacks, luma distance | 40.5 dB | 35.5 dB |
| Boat with RefPacks, fine detail (original 43.0) | 43.1 | 42.1 |

Rejected in the same tests: NVFP4 transformer weights (half the fine detail and quieter sound), DPM++ 2M and Euler (louder quiet passages above 2 kHz), reuse from step nine, four dense attention steps instead of seven, and fewer than six live blocks at the front.

The boat and a five second garage take ran on the published worker image. One reply of the garage take was cut on purpose and its movie arrived incomplete. The worker sent the whole movie again in 12 s, with 4.8 s of execution and no new render.

Three other changes do not alter the result. Models stay in locked system memory between takes, so a warm worker loads them in about 2 s instead of 27 s. The movie is encoded while the picture decodes. Sound is decoded first.

#### Where conditioning travels

A 4090 prepared the input and a separate 5090 rendered it. The first complete trip took 607.96 s including 357.90 s waiting for the encoder. With the same conditioning already uploaded, the same renderer returned the movie in 157.04 s including a 2.69 s queue. Its transformer load time went from 9.16 s to zero and its sampling time stayed near 139.5 s. This repeat excludes fresh encoding and transfer.

On the first path the client received 60,385,855 bytes of stream pages and uploaded a 45,281,552-byte file to private storage in 15.06 s. On the direct path the encoder uploaded it and the client received just 1,437 bytes of stream pages. File digests matched. The repeat benefited from existing storage, so do not use it as a fresh upload timing. Two new inputs of 9.73 and 25.65 MB took about 5.6 and 6.6 s respectively for upload plus client confirmation. During the sequence the next encoder started only once the current render had an accepted ticket.

#### Ten-shot sequence

Ten consecutive frozen requests from the selected cut used 15 previously compiled source packs and eight distinct sets. The 1120 × 640 movies contained 158–192 frames each and one to five pictures. We used the native weight pins, eight feed-forward chunks and one attention group. The first four files passed through the Mac. The next six used direct cloud upload, with median upload plus confirmation of 6.05 s and a range of 4.93–33.30 s. Each of the nine follow-up encodes and transfers finished before the preceding movie became playable.

Both the encoder and renderer recorded nine model hits in ten requests. The sequence took 1,954.89 s from the first encoder submission until the last playable movie. All ten movies and matching latents passed checksum and decode checks. A joined review copy preserved 1,784 H.264 frames and 74.33 s of stereo sound. Both queues together recorded 1,911.283 s of execution, about $0.99 at the catalog rates. This series included changing the handoff after shot four. It cannot isolate the effect of that change or establish a speedup against an unsplit ten-shot batch.

Across the complete campaign 35 accepted requests completed without job failures or retries. One HTTP 409 before acceptance was reconciled against the empty queue before submission. The execution total of 5,467.790 s cost approximately $2.84 at the measured rates, excluding startup, idle time and disk. The test dataset was removed after the receipts and delivered files matched. The ordinary app route remains the combined worker. A separate split job can benefit a repeat with identical conditioning, but a fresh encoder worker and transfer can cost more than the model load they save.

### 25 December 2026 · 5090 Serverless screening

The host in Iceland ran the [image built from this source](https://github.com/RationallyPrime/concept-studio/tree/e615656e6a8c009acfedcd03cc9e33fa73622bd6/pod/render). All 34 repository files in the worker layer matched that revision. RunPod reported one running worker. The input was a single 640 × 1120 shot, 124 frames at 24 fps, with 32 kHz stereo audio. Six compiled pictures contributed 4,200 tokens. Keep the same seed, graph, preset, packs and 30-step schedule. The controls ran seven dense NVFP4 DeCo steps and 23 sparse Sol steps, eight feed-forward chunks and one head group. BF16 Flash and 700 BF16 projection calls handled the text and pictures. No input VAE work ran.

| Request | RunPod delay (s) | Execution (s) | Sampling (s) | Playable on Mac (s) | Sampled peak (GiB) | Reused steps |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First install | 464.63 | 188.93 | 141.13 | 659.21 | 24.70 | 0 |
| Immediate repeat | 1.95 | 181.10 | 140.91 | 184.19 | 24.72 | 0 |
| After idle | 2.24 | 182.21 | 140.38 | 183.59 | 24.57 | 0 |
| Measure only | 2.31 | 186.29 | 140.82 | 194.33 | 24.96 | 0 |
| Reuse | 2.36 | 158.84 | 119.46 | 167.02 | 24.98 | 5 |

RunPod execution includes sampling and streaming the retained latent. Playable time starts before uploading the request and ends when the locally assembled MP4 passes ffprobe. The movie can arrive before the latent finishes streaming. All outputs also passed a complete video and audio decode, archive checks and SHA-256 verification. For follow-ups the same worker ID returned, including after the endpoint reported zero running workers 35 seconds after verification. A different host can incur a fresh install.

The first three requests were byte-identical. The repeat mean was 183.89 s to playable. Loading the text model took 21.64, 14.69 and 12.33 s, respectively. The text stage took 3.00, 1.99 and 2.04 s and peaked at 19.18–19.48 GiB. Sampling set the whole-device peak. This differs from the previous pod table in runtime, encoder, feed-forward implementation and memory sampling. Treat it as one measured configuration.

The `reuse` request in this comparison belongs to that revision. The current worker takes `"reuse": true` and [reuses the middle blocks](h3_reuse.py) instead.

To reproduce the comparison on an authorised queue, save the full serialized request once and submit the same bytes for the first three runs. Send the first repeat as soon as the movie is playable. For the second repeat, wait for zero running workers. Record the worker identity privately. Then copy the input and set only `reuse` to `{"mode":"measure","threshold":1.0}`. Afterwards use `{"mode":"reuse","threshold":0.125}`. The measurement pass computed all 30 steps and compared 11 possible skips. The lower threshold selected late candidates with smaller prediction errors in both streams. The worst relative sound prediction error among those candidates was about 25%, compared with 62% at step six. Prediction error alone cannot establish audible quality.

Actual reuse ran the output heads and solver but skipped the transformer stack on steps 19, 21, 23, 25 and 28. Sampling time fell by 15.1% and time to playable by 9.2% against the two full repeats. With every frame and stereo sample decoded, relative L2 distance from the first take was as follows.

| Difference from first take | Full repeat | After idle | Measure only | Reuse |
| --- | ---: | ---: | ---: | ---: |
| RGB video | 2.66% | 2.59% | 2.74% | 2.86% |
| Stereo waveform | 16.52% | 12.26% | 10.65% | 25.39% |

These distances measure signal changes. They cannot establish perceptual quality. Repeat outputs varied with identical inputs. Reuse changed the waveform more than either repeat and saved 16.87 s to playable. Keep it experimental pending matched listening and motion review across seeds, including dialogue. No automatic routing or quality decision follows from this single shot.

The five jobs completed without retry or failure. RunPod reported 897.374 execution seconds, equivalent to about $0.47 at the observed $1.89 per GPU-hour. That estimate excludes startup, idle time and disk. Use the settled endpoint bill for costing. The queue returned to zero running workers, with FlashBoot ready to resume.

## What the CPU checks establish

| Check | Evidence and limit |
| --- | --- |
| Archived workload | Three original Euler/Simple graphs, each with six empty slots, one relay shot and the named Ref2VA weights. ClipLoops and the pinned tokenizer agree on the composed prompt and IDs. The 9:16 preset at 0.7 MP yields 640 × 1120, 243 frames at 24 fps. 72 latent frames × 35 × 20 patches give 50,400 video rows. Two channels × 405 give 810 audio rows. The 195 text rows include the actual field headings. Total 51,405. |
| Four files | [Pinned descriptors](h3_int8_weights.json) total 40,427,703,523 bytes (37.65 GiB). All 932 transformer, 1,954 Heretic, 850 picture and 917 sound tensor descriptors matched the model definitions and header hashes. Header receipts alone cannot verify scale values, every format tag or payload integrity. |
| Random draws | [The oracle](h3_noise_oracle.py) matched Comfy's two initial CPU streams, packed indices, model-precision rotary positions and all 29 full-size joint ER SDE draws for each archived seed. It also compared three synthetic picture restarts per seed and both solvers on small fixed inputs. CUDA uses a different generator. |
| Reduced models | [Paired tests](tests/test_h3_parity.py) ran ClipLoops and a one-block packed DiT with Kitchen eager INT8 for 30 steps. Empty ER SDE with FETA and NAG-lite, and Euler with a synthetic picture, matched normalized latents and both raw heads at the six probes. [Component checks](tests/test_h3_components.py) used reduced Qwen and VAEs. The video test used CPU SDPA on both sides instead of CUDA INT8 attention. These tests establish no full-model quality or speed result. |
| Production sequence | Ten consecutive selected requests from cut positions 2–11, four locations, 15 source packs, eight distinct compiled sets and 29 selected pictures. Source and assembled digests, shot seeds and timing were checked. Only the transformer and text encoder filenames changed. No selected request had adapters. No live submission. |

### Reproduce offline

Use Python 3.12 and FFmpeg with libx264, AAC and ffprobe. The CPU environment used torch 2.15.0, torchvision 0.29.2, comfy-kitchen 0.2.41, diffusers 0.43.0, transformers 5.22.2, accelerate 1.16.0, safetensors, Pillow, NumPy and pytest. The oracle also needs Comfy's dependencies. Set `COMFY` to the local [c5751c81 checkout](https://github.com/Comfy-Org/ComfyUI/tree/c5751c81abe131202eea9e4c66d000589013dd0b) with the three original tokenizer files. For the baseline only, keep [KJNodes ab72eda7](https://github.com/kijai/ComfyUI-KJNodes/tree/ab72eda7ffad6280422d71ab7d54d3fb87c0ba18) at `$COMFY/custom_nodes/ComfyUI-KJNodes`. The isolated launcher checks the hash of its MiniMax module and loads the feed-forward node that the v4 profile looks up at execution.

Set `PRIVATE` to the study directory with the three original stock JSON files in `jobs/` and four bounded header receipts in `int8-offline/`. Set `V4` to the organized v4 API graph, `PRODUCTION` to the local cut with its original requests and full-resolution packs, and `CASES` to a **new** directory. These are Bash commands. Omit both production options and the sequence check when only the archive is available.

```bash
set -euo pipefail
umask 077
export HF_HUB_OFFLINE=1 OMP_NUM_THREADS=2 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1
TOKENIZER="$COMFY/comfy/text_encoders/qwen25_tokenizer"
HEADERS="$PRIVATE/int8-offline"
test "$(git -C "$COMFY" rev-parse HEAD)" = c5751c81abe131202eea9e4c66d000589013dd0b
PYTHONPATH="$COMFY:$COMFY/.venv/lib/python3.12/site-packages" python -m pytest -q -rs \
  pod/render/tests/test_native_h3.py pod/render/tests/test_h3_*.py
python -m pod.render.h3_workloads --jobs "$PRIVATE/jobs" --v4 "$V4" \
  --tokenizer "$TOKENIZER" --production "$PRODUCTION" --first 2 --output "$CASES"
python -m pod.render.h3_int8 "$CASES"/0?/{original,euler,er_sde_only,er_sde}.json \
  --tokenizer "$TOKENIZER" --headers "$HEADERS" --check
python -m pod.render.h3_int8 "$CASES"/sequence/??/request.json --production "$PRODUCTION" \
  --tokenizer "$TOKENIZER" --headers "$HEADERS" --check
read -r -a SEEDS <<<"$(python -c 'import json,sys; print(*(json.load(open(p))["cases"]["original"]["resolved"]["seed"] for p in sys.argv[1:]))' "$CASES"/0?/receipt.json)"
python -m pod.render.h3_noise_oracle --comfy "$COMFY" --device cpu --seed "${SEEDS[@]}"
```

Check the skip summary. Only the Blackwell kernel test should skip with the complete CPU environment. With no Comfy installation the optional paired tests skip too. The native command never imports Comfy. For a separate Comfy virtual environment, include its installed dependencies on `PYTHONPATH` for the noise oracle as well.

[The case builder](h3_workloads.py) writes byte-identical originals and a field-by-field diff for every derived graph. Use the same file for every runner. The v4 graph itself specifies Euler/Simple. The comparison deliberately selects ER SDE/SGM Uniform.

| Per-seed file | Difference from the executed control |
| --- | --- |
| `original.json` | None. The negative is present but inactive. FETA is off. The cockpit requests tiled decode. |
| `euler.json` | Turns off the outer tiled decode switch only. |
| `er_sde_only.json` | Same untiled setting plus the sampler and scheduler change. Pair with `euler.json` to isolate the recipe. |
| `er_sde.json` | Main comparison. Also adopts v4 guidance and memory controls, including four feed-forward chunks, text offload setting, FETA, and active NAG-lite with the archived negative. No dummy image, route change, adapters, draft or refinement. |

The pinned H3 VAE implements its own spatial and temporal windows. Its `decode_tiled` delegates to `decode`. Native uses these intrinsic windows with no outer tiling. Model residency is runner-specific. A PRO 6000 keeps loaded weights across jobs. A 5090 releases each stage before mapping the next, avoiding simultaneous host copies of both large models. The 5090 runs below cover single shots without adapters, including a [separate RefPack study](H3-GPU-SELECTION.md).

## Native encoder and feed-forward changes

The standalone worker now uses **BF16 Flash attention and BF16 matrix multiplication** for ordinary takes. The [encoder](h3_components.py) keeps all 350 NVFP4 language projections packed between calls. It expands the current weight to BF16, multiplies in BF16 and returns the result to the FP32 residual stream. Vision attention stays bidirectional. Language attention stays causal with 64 query and eight key/value heads. A missing Flash kernel fails the take.

Use `--qwen nvfp4` to try packed matrix multiplication. [Kitchen](h3_quant.py) quantizes each activation matrix in blocks of 16 values, pads the row count to a multiple of 16 and passes both packed operands and their scales directly to the cuBLAS FP4 kernel. It crops the extra rows before restoring the original shape and residual dtype. No full-size unpacked weight is needed in this path. Neither option changes the diffusion transformer, which still uses INT8 ConvRot.

Use `--qwen reference` for the previous FP32 multiplication and math attention. All parity traces require this setting and select it automatically if omitted. The pinned [Comfy text loader](https://github.com/Comfy-Org/ComfyUI/blob/c5751c81abe131202eea9e4c66d000589013dd0b/comfy/sd1_clip.py#L109-L120) requests full-precision multiplication. [Comfy’s attention dispatcher](https://github.com/Comfy-Org/ComfyUI/blob/c5751c81abe131202eea9e4c66d000589013dd0b/comfy/ops.py#L83-L105) checks PyTorch kernel eligibility. The archive lacks the device trace needed to identify the old CUDA kernel.

### 5090 matrix multiplication test

Same Heretic checkpoint, prompts, 29-row negative prompt and previously compiled still RefPacks. Both new paths kept Qwen resident and used BF16 Flash. We verified 700 projection calls per trial, with three timed repeats per case after one initial pass. Positive and negative output digests matched across repeats for each case. Encoder time excludes model loading. The Flash-only column reuses an earlier 5090 test that kept FP32 multiplication. We did not rerun that control.

| RefPack tokens | Qwen rows | Flash only s | BF16 s | Packed FP4 s | BF16 peak MiB | Packed FP4 peak MiB |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 145 | 0.469 | 0.186 | 0.483 | 17,086 | 16,866 |
| 1,400 | 1,561 | 2.013 | 0.754 | 0.515 | 17,926 | 17,826 |
| 2,800 | 2,977 | 3.558 | 1.352 | 0.871 | 18,806 | 18,786 |
| 4,200 | 4,393 | 5.097 | 2.003 | 1.342 | 19,666 | 19,766 |

Times are medians. Peaks are maximum whole-card readings sampled at a target interval of 50 ms across the four passes. At six pictures the initial pass was 1.99 s for BF16 and 2.70 s for packed FP4. The positive embeddings differed from the saved Flash-only result by 7.67% and 33.76% relative L2 respectively (cosine 0.9971 and 0.9413). BF16 was faster on text alone and closer to the saved six-picture result. Packed FP4 saved 0.66 s over BF16 on six pictures. Check complete takes with sound before making a quality or routing decision. No new movie was generated in this test.

### Generation time and memory

The longest 640 × 1120 run with 4,200 saved tokens spent 472.78 of 533.87 seconds in generation. [Feed-forward work](singularity.py) now normalizes each chunk and updates its own residual rows. At 84,699 rows with eight chunks this reduces one BF16 temporary from 868.5 to 108.6 MiB by shape. [CPU checks](tests/test_h3_chunked_ff.py) compared the original and chunked arithmetic across prefix, audio and video boundaries. The independent effect of this change on whole-card memory and GPU speed remains unmeasured.

The largest published opportunity to investigate is reuse between generation steps. [NVIDIA’s 5090 measurements](https://nvlabs.github.io/Sana/Sol-Engine/H3-OnDevice/) went from 708.3 s with Sol to 231.2 s with reuse. Their [released configuration](https://github.com/NVlabs/Sana/blob/b4f23614124de8333141ca08ecf847b81db8dd5b/config/minimax_h3/rtx5090_fullopt.toml) uses 50 steps and BF16. Their [TeaCache code](https://github.com/NVlabs/Sana/blob/b4f23614124de8333141ca08ecf847b81db8dd5b/models/minimax_h3/RTX5090/teacache.py#L125-L191) checks changes before block zero. Measure audio and video changes separately before skipping any computation in the 30-step INT8 worker. Check guidance transitions, dialogue, synchronization, motion and identity. Two full-size BF16 buffers at 84,699 rows would consume about 1.70 GiB. The standalone command and ordinary queue requests compute every step. The [separate queue](#native-serverless-queue) can measure or test reuse on explicit request.

## RTX 5090 pod check · 25 December 2026

One 32 GB RTX 5090 in Iceland, PyTorch 2.10.0+cu130, Kitchen 0.2.41, FlashInfer 0.7.6.post1. The first Euler oracle caught a numerical mismatch on CUDA. Evaluating the sigma division and subtraction on the device, as Comfy does, restored exact agreement without changing tolerance. The rerun matched the initial CPU streams, picture restarts, all 87 CUDA draws across the three seeds, and both reduced solver checks. ER SDE used shared replayed noise. The synthetic 51,405-row GPU test exercised ConvRot, FlashInfer NVFP4 dense attention, both Sol paths, NVFP4 expansion and INT8 picture attention.

A separate native text-only render used the four full, digest-verified files on temporary local disk. This exercised the worker directly, independently of the archived job reader and the snapshot mount. At 640 × 1120 and 24 fps, the aligned five-second request generated 124 frames. The saved 120-frame copy has 5.000 seconds of H.264 video and stereo AAC at 32 kHz. The 26,459-row sample ran all 30 ER SDE/SGM Uniform steps with FETA and NAG-lite, seven FlashInfer dense steps and 23 Sol steps. Both retained latents reopened with finite values.

| Stage | Wall seconds | Highest sampled whole-device GiB |
| --- | ---: | ---: |
| Load and encode text | 16.46 | 17.54 |
| Load transformer | 9.49 | 20.51 |
| Sample | 83.34 | 25.32 |
| Load and decode picture | 5.52 | 4.73 |
| Load and decode audio | 0.81 | 1.72 |
| Encode movie and verify | 2.06 | 1.50 |

The worker took 117.93 s from beginning the monitored take through saving and verification. This excludes pod startup, software preparation, weight staging and download to the client. In 1,176 readings at a requested 100 ms interval, the peak was 25,928 of 32,607 MiB, leaving 6.52 GiB at that sample. Shorter peaks can be missed. PyTorch separately recorded 23.36 GiB allocated and 24.64 GiB reserved at their respective peaks. These pod timings cannot establish a serverless speedup. Matched full-weight Comfy comparisons, long reference takes, and blind A/V review remain open.

The stock FlashInfer wheel lacked these prebuilt H3 modules. Before rental, on a Linux x86-64 build host with CUDA 13 development tools, build the five SM120a programs against the pinned FlashInfer package. Package their AOT paths with the same version in the runtime environment. The runtime does not need a compiler.

```bash
export FLASHINFER_CUDA_ARCH_LIST=12.0a TVM_FFI_DISABLE_TORCH_C_DLPACK=1
python - <<'PY_BUILD'
import shutil
from flashinfer.jit import cake_minimax_h3_sm120_nvfp4_varlen_attention as h3
from flashinfer.jit.core import build_jit_specs

specs = [p.spec("sm_120a") for p in (
    h3.PREPROCESS_HEAD_MAJOR, h3.ATTENTION_SFSEL_LEAD, h3.ATTENTION_SFSEL_TAIL,
    h3.ATTENTION_LEAD, h3.ATTENTION_TAIL,
)]
build_jit_specs(specs)
for spec in specs:
    spec.aot_path.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(spec.jit_library_path, spec.aot_path)
PY_BUILD
```

## RTX 5090 memory tests at 0.7 MP

A second 32 GB RTX 5090 ran the same text-only shot, seed and four pinned weights in fresh processes at 640 × 1120 and 24 fps. At 10 seconds H3 aligned to 243 frames and 51,355 rows. At 15 seconds it aligned to 362 frames and 76,251 rows. Both include 145 text rows. We kept the original frames and stereo audio. This direct worker test leaves the 1344 × 768 reference workload, serverless and the full Comfy comparison open.

Before the fix, both 15-second attempts failed on the first step. Going from four to eight feed-forward chunks reduced the first projection from 1,043 to 521 MiB. FlashInfer still needed another 1.02 GiB with only 570 MiB free. Releasing the last chunk view and retaining only the packed dense inputs through the FlashInfer call allowed the shot to finish with four chunks.

The worker reads `profile.feedforward_chunks` and `profile.attention_head_chunks` from the job's VRAM profile. One head group processes all 56 heads. Eight groups process seven at a time, preserving every token and the original head order. Sol stores statistics by layer and head group. NAG and FETA run after the groups rejoin. To test expandable segments, start a fresh process with `PYTORCH_ALLOC_CONF=expandable_segments:True` before importing PyTorch. The worker inherits the caller's allocator settings. The matched Comfy launcher still requires the original one-group control.

Each run used seven FlashInfer NVFP4 steps and 23 Sol steps. Worker time covers model loading through verification. The peak is the highest whole-card reading sampled at a target interval of 100 ms. Brief peaks can go unseen. The first row predates the memory fix.

| Frames | Feed-forward chunks | Attention groups | Expandable segments | Worker seconds | Sampling seconds | Peak GiB | GiB free at peak |
| ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: |
| 243 | 4 | 1 | Off | 246.65 | 196.05 | 29.82 | 2.02 |
| 362 | 4 | 1 | Off | 389.13 | 337.08 | 30.29 | 1.55 |
| 362 | 4 | 1 | On | 390.97 | 337.49 | 30.95 | 0.89 |
| 362 | 8 | 1 | On | 391.69 | 338.39 | 30.46 | 1.39 |
| 362 | 8 | 8 | On | 405.28 | 355.66 | 27.67 | 4.17 |

With one head group and expandable segments on, four and eight feed-forward chunks had identical PyTorch peaks of 28.87 GiB allocated and 29.78 GiB reserved. The four-chunk run had a brief 507 MiB rise in whole-card usage. The FlashInfer eight-group run includes 3.01 s spent saving one input for a separate attention check. All complete movies decoded with the expected frame counts and 32 kHz stereo audio. These are single runs per configuration with a common seed. The final latents varied across runs, so the identical FlashInfer and Sol single-layer results below do not establish end-to-end equivalence.

In a separate single-layer check, one real INT8 projection processed synthetic inputs with 76,251 rows. Complete dense and Sol outputs and the saved Sol statistics matched byte for byte across one, four and eight groups, including the next sparse call. Peak allocated PyTorch memory across those calls was 8.43, 6.24 and 5.62 GiB respectively. Grouping tradeoffs vary by call. With guidance off, streaming all heads through Sol took 5.37 GiB while eight groups used 5.60 GiB. These figures exclude the other model layers.

### Attention comparisons on the 5090

A private probe reused the normalized packed input from block index 8 of step one on the 362-frame shot. The four methods saw the same 76,251 rows and 56 heads together. Each ran in its own process with two warm-ups, then seven timed and synchronized calls including input preparation. The BF16 reference used PyTorch Flash Attention. The reference output hashes agreed across processes.

| Method | Median ms | Extra allocated GiB | Relative L2 vs BF16 | Video rows | Audio rows |
| --- | ---: | ---: | ---: | ---: | ---: |
| [NVIDIA DeCo](https://github.com/NVIDIA/TensorRT-LLM/tree/v1.4.0rc8/tensorrt_llm/_torch/visual_gen/cute_dsl_kernels/blackwell/deco_attention) NVFP4 | 187.35 | 2.62 | 4.13% | 4.12% | 4.70% |
| FlashInfer NVFP4 | 189.38 | 4.97 | 9.47% | 9.46% | 10.20% |
| Sol direct, sparse | 76.18 | 3.50 | 7.47% | 7.47% | 0.67% |
| BF16 | 760.86 | 1.03 | Reference | Reference | Reference |

The shared input stayed live for this isolated check. The table shows peak PyTorch allocation above that input. FlashInfer needed three contiguous copies while DeCo used direct views. DeCo ran prebuilt SM120a preparation and attention with NVFP4 for both products, rank 32/32, threshold 4 and no Q/K smoothing. The standalone probe used PyTorch 2.10's current-stream capture query. The Sol check used the same normalized input directly with the same sink blocks, tau and extra tokens. It excludes the worker’s chunked input projection and reuse of statistics across steps. This first-step comparison measures numerical error on one input. The recipe switches to sparse attention later.

For the full render, a private test runner swapped only the first seven steps from FlashInfer NVFP4 to DeCo NVFP4. Both completed 362 frames with eight feed-forward chunks, one head group and expandable segments enabled. The runner verified 350 DeCo and 1,150 Sol calls across 50 blocks. The movie reopened at 24 fps with stereo AAC at 32 kHz. Both retained tensors were finite.

| Dense steps 1–7 | Sparse steps 8–30 | Head groups | Worker seconds | Sampling seconds | Peak GiB | GiB free at peak |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| FlashInfer | Sol | 1 | 391.69 | 338.39 | 30.46 | 1.39 |
| DeCo | Sol | 1 | 391.64 | 339.63 | 29.58 | 2.26 |
| FlashInfer | Sol | 8 | 405.28 | 355.66 | 27.67 | 4.17 |
| DeCo | Sol | 8 | 404.19 | 351.12 | 27.10 | 4.75 |

With one head group, DeCo used 900 MiB less peak whole-card memory than FlashInfer and the two runs finished within 0.1 s of each other. That pod comparison did not cover Serverless or blind quality. The prebuilt DeCo modules and test runner remain outside the repository. The standalone CLI keeps its default kernel. The separate queue uses DeCo for the dense steps.

**Eight groups with DeCo and Sol.** We repeated the DeCo shot with eight groups of seven heads for both methods. Only the attention group count changed. DeCo used the same prebuilt SM120a NVFP4 attention kernel and a preparation kernel compiled off the pod for the smaller groups. On the same saved input, the grouped DeCo output differed from the ungrouped output by 0.073% relative L2. That measures one layer. No visual or sound preference follows from it.

The full run verified 2,800 DeCo and 9,200 Sol group calls, all 362 frames, stereo sound and finite retained tensors. Grouping freed 2.48 GiB of peak memory and added 12.55 s. The seven dense steps took 1.05 s less, the 23 sparse steps took 12.53 s more and the remaining work took 1.07 s more. At the held pod rate of $1.39/hour, worker time alone works out to $0.151 and $0.156. These estimates exclude storage, setup and idle time.

### RefPack cost by shot length

The [GPU selection guide](H3-GPU-SELECTION.md) records the full 124-, 243- and 362-frame comparison using the same compiled RefPacks. At 124 frames all four loads fit with attention unsplit. With 4,200 saved tokens, reading the text and pictures used more memory than generating the clip. That held at all three lengths. Use the stage measurements in the guide when estimating whether a window fits.

## GPU comparison commands

No rental is started here. Run only the steps covered by the approved rate, time and total. Use a single dedicated SM120 card, the same driver, packages, clocks and offline source on both arms. Preinstall the CUDA wheels and SM120 FlashInfer diffusion operators in the image. Require the NVFP4 varlen attention entry point and the prebuilt Kitchen kernels. [FlashInfer JIT is disabled](https://github.com/flashinfer-ai/flashinfer/blob/main/flashinfer/jit/core.py). Fail on a missing cache or a runtime build.

**Start with no model files.** In the prebuilt environment run the random-stream oracle and the real-shape kernel test. The latter exercises ragged dense attention, both Sol passes, ConvRot SwiGLU, NVFP4 expansion, packed FP4 matrix multiplication and INT8 VAE attention using synthetic data. A skip is a failure on this card.

```bash
export HF_HUB_OFFLINE=1 FLASHINFER_DISABLE_JIT=1 OMP_NUM_THREADS=2
export TVM_FFI_DISABLE_TORCH_C_DLPACK=1 FLASHINFER_CUDA_ARCH_LIST=12.0a
nvidia-smi -q
python -c 'import torch; assert torch.cuda.is_available() and torch.cuda.device_count() == 1'
python -m pod.render.h3_noise_oracle --comfy "$COMFY" --device cuda --seed "${SEEDS[@]}"
python -m pytest -q -s -rs pod/render/tests/test_h3_int8.py::test_prebuilt_blackwell_kernels
```

**Full weights require a separately provisioned immutable mount.** Use the [native cache](#native-serverless-queue). Set `SNAPSHOT` to the directory named by its exact 40-character commit `REVISION`. Its `inventory.json` must be a list of the four pinned `path`, `bytes` and `sha256` triples. Check full payload digests at provisioning. The runner checks the inventory, lengths, available LFS addresses and header hashes without rehashing model bytes on paid time. The full-file preflight also checks all layer tags and scales. The untimed Comfy probe writes `kernels.json` and checks CUDA dispatch for ConvRot and NVFP4 expansion, the embedding gather, INT8 decoder attention and FP32 audio. The header-only command cannot replace it. The older Studio Ref2VA cache has a different transformer and text encoder.

The DiT and picture decoder use 200 and 144 INT8 projections respectively, one FP32 scale per output row, ConvRot group size 256. Heretic has an INT8 embedding table with scalar scale and 350 NVFP4 projections with packed nibbles, swizzled E4M3 block scales and FP32 tensor scales. Comfy's text loader requests full-precision multiplication. The native reference setting uses that multiplication for the matched run. The audio VAE is FP32. A change in dispatch or loaded dtype invalidates the pair.

Set `OUT` to a fresh private scratch directory with room for several GiB per trace. Use `--flashinfer` on the reference and `--dense flashinfer` on native for matched dense calls. The baseline process can exit before native starts.

```bash
mkdir -m 700 "$OUT"
job="$CASES/01/er_sde.json"
trace="$OUT/comfy-trace"
mount_args=(--snapshot "$SNAPSHOT" --revision "$REVISION")
native=(python -m pod.render.h3_int8 "${mount_args[@]}" --tokenizer "$TOKENIZER" --qwen reference)
baseline=(python -m pod.render.h3_baseline "${mount_args[@]}" --comfy "$COMFY")
"${native[@]}" "$job" --check
"${baseline[@]}" "$job" --flashinfer --trace "$trace" --output "$OUT/reference"
python -m pod.render.h3_noise_oracle --device cuda --trace "$trace" --seed "${SEEDS[0]}"
for mode in compare replay denoiser decode; do
  "${native[@]}" "$job" --dense flashinfer --trace "$trace" --mode "$mode" --output "$OUT/$mode"
done
```

Stop at the first mismatched draw. `compare` regenerates noise, `replay` forces the saved draws to isolate solver effects, and `denoiser` restores the conditioning and all 30 model inputs to preserve Sol's previous-step statistics. Only a matched Comfy trace can establish head parity. Report relative L2 and cosine separately for video and audio at steps 1, 6, 7, 8, 15 and 30. Reject any raw head above 0.005 relative L2. `decode` runs just the two decoders on the identical saved normalized latents. Inspect input embeddings, references when present and each decoder separately. Forced replay never proves RNG parity. Traced or profiled runs are ineligible for timing.

### Timing after parity passes

```bash
"${baseline[@]}" "$job" --output "$OUT/fresh-a"
"${baseline[@]}" "$CASES"/0?/er_sde.json --resident --flashinfer --output "$OUT/resident-comfy"
"${native[@]}" "$CASES"/0?/er_sde.json --dense flashinfer --output "$OUT/resident-native"
"${native[@]}" "$job" --dense flashinfer --profile-step 8 --output "$OUT/sparse-profile"
"${native[@]}" "$job" --dense flashinfer --profile-step 6 --output "$OUT/dense-profile"
"${native[@]}" "$CASES"/sequence/??/request.json --production "$PRODUCTION" \
  --dense flashinfer --output "$OUT/sequence"
```

These are individual local runs. Repeat with new output directories and alternate order across all three matched seeds before reporting paired differences. A launches fresh Comfy. Resident Comfy reuses the process and requests FlashInfer on dense steps. **This is a partial B** until model retention is confirmed and saving overlaps decoding. No native speedup claim can be based on it. Stock dispatch counts calls at Comfy's SDPA boundary. Inspect device traces for the actual kernel. Expect 350 dense and 1,150 Sol calls on this graph. A declined kernel, changed count, compile, cache mix-up, missing audio, failed decode or different graph invalidates a timing pair.

The native manifest contains stage wall times, device allocation and reservation peaks, process RSS high-water marks, packed calls, weight hits and per-step CUDA times. The private step traces distinguish attention, projections and other kernels. Account for gaps explicitly and withhold attribution above 5% unexplained. `local.json` includes read-through-verified-file latency. A `cancel` file under the current output root interrupts at the next stage or denoiser step boundary. Check clean-process replays after cancellation and failure before accepting reuse.

Keep the ten-shot sequence separate. Submit in order after the previous playable file. Record first playable, all ten, each latency and cache category. There is no adapter, vision-feature or prepared-reference reuse in this command. Require the same cadence in both reference arms. Separate cold host, cold worker with cached weights, live repeat and changed-input repeat. Only an endpoint test can establish queue, billing, scale-down, return time and time to playback on the Mac. Neither card has those measurements. The long reference workload and two-beat location-pack job are still outstanding. Adapters, one-takes, FL2VA and Studio routing remain outside this comparison. Screen paired movies blind with sound before any adoption.
