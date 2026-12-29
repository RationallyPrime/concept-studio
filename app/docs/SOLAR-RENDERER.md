# Full scene in ConceptStudio

Use **Staging → Follow the blocking → Full scene** for a directed H3 shot. Studio retains the clean, unannotated Blockout movie and any chosen opening picture, resolved at the shot canvas. The same picture well accepts an imported picture, a kept generation or the previous shot’s last frame. A changed take must keep its original inputs on replay. Never send an arbitrary graph from a project to this queue.

## What to send

The request has a six-field shot description under `graph` (width, height, frames, seed, summary and description) and `assets` named `structure.mp4` and optionally `first.png`. Each file has a SHA-256 digest, byte count and either inline base64 or an immutable private Hub URL. Studio reviews the cost, checks access, stages large files with consent and retains the queue and job receipts for Stop and Collect. The worker checks media, runs a fixed recipe and streams a single picture-only movie with size and digest. No audio file or cast recording travels with it. A local sound mix becomes a new take.

The original 28 December implementation used [SolarRenderer](https://github.com/Enderfga/SolarRenderer/tree/fa8e6f18695552c9d9a999996b7d44db2cf11d69/comfyui) on the pruned Ref2VA INT8 base. Both adapters use strength 1 with four evaluations and held silence. The runtime starts ComfyUI locally for each job. The [short cache](https://huggingface.co/RationallyPrime/h3-solar-short-int8/tree/6f7b3a178cfd1d45e64401ea6fbda2e44af88335) and [continuous test cache](https://huggingface.co/RationallyPrime/h3-solar-long-int8/tree/a8f89e7954d275de90505f6a54689909818ffebb) each carry five files totalling 50.17 GB. They share the transformer, Qwen encoder and video VAE. Only the matching pair of adapters differs. The worker checks the inventory hash, mounted sizes and named blob hashes. It fetches a 103 KB encoded silence reference at the pinned source revision and verifies its SHA-256.

## Native Full scene, 29 December 2026

Both Studio queues use the native `solar-quant` target, a [dedicated three-file snapshot](https://huggingface.co/RationallyPrime/h3-solar-short-fused-int8/tree/c6ad4b0985e0ff6b24738ef57a5fa3c8c88846c7) and the same four-step recipe. The worker runs without ComfyUI. Its Qwen encoder accounts for per-token embedding scales and AWQ input scales, using BF16 projections. It sees the blocking at two frames per second, plus the optional held opening. The temporal VAE encodes the complete guide. Both anchors share the generated video clock. The fused INT8 transformer uses DeCo for the four evaluations and holds the audio at encoded silence. This follows the short SolarRenderer schedule, distinct from the sparse H3 generation route.

The PRO keeps all three models on the GPU between requests. The 5090 loads them in stages, using eight attention groups. Both use eight feed-forward chunks. Keep the queue name and revision in the saved receipt. Studio uses a new queue for new jobs and can still collect a submitted v1 movie.

The original 158-frame 1344 × 768 shot was rerun on isolated cached Serverless endpoints. Each had zero minimum workers and one maximum. The PRO started with a separate 22-frame saved Studio job (196.58 s delay, 31.58 s execution). Both 158-frame PRO runs were warm. The 5090 started with the courtyard. Driver peaks are sampled, and prices cover execution only.

| Card and trial | Delay | Execution | Peak used | Execution cost |
|---|---:|---:|---:|---:|
| PRO after short job | 2.03 s | 130.93 s | 54,309 MiB | $0.134 |
| PRO repeat | 2.08 s | 123.78 s | 54,309 MiB | $0.127 |
| 5090 first | 281.54 s | 199.97 s | 30,758 MiB | $0.105 |
| 5090 repeat | 2.25 s | 170.34 s | 30,758 MiB | $0.089 |

The two runs on each card had identical movie digests within that pair. The cards produced different movies. Against the previous two-adapter worker’s 396.61 s and 247.38 s repeats, native execution fell by 57% on the 5090 and 50% on the PRO. The sampled pictures retained both actors, the approach and the courtyard. The distance at which they stopped differed from the original. These measurements compare the complete workers and do not isolate attention speed or establish perceptual equivalence. Both native workers still fetch and verify the small encoded silence file. The earlier 28 December tests below document the previous route.

## Repair in Take review, 29 December 2026

Both edits create a separate take. Studio freezes the original movie and the approved edit. The worker receives the complete movie, one rectangular box, a feather distance and a half-open interval on the 24 fps shot clock. The picture is re-encoded. The limits are one upright H3 picture up to 1344 × 768 pixels by area, sides divisible by 32, at most one audio track, 3,601 source frames and 158 marked frames. Keep the original when comparing or retrying.

### ReFrame in the app

Use `reframe-serverless` image `studio-reframe-f03dbeb6446e` on a PRO with the [repair cache](https://huggingface.co/RationallyPrime/h3-reframe-int8/tree/02e3d2eb805e9e782c3ead3281f020974878a33d). The worker reserves up to 13 lead frames, rounds the context to the H3 grid, gives the model one extra cell around the mark and blends only the approved box during the requested frames. It copies the original audio stream. A trial using timestamp-based overlay lost frames. The worker now composites by decoded frame number and verifies the result.

Use the café excerpt at 896 × 512, 170 frames. Mark [126, 152), box [256, 320, 384, 192], feather 22. Include the handle and fingers. A narrower box left an extra handle. All 26 wide crops showed contact. RunPod delay was 4.12 s and execution was 39.91 s ($0.041), with 41,747 MiB peak. The delivered MOV decoded to 170 frames at 24 fps and retained the 48 kHz audio stream hash. This is a fixed box. Use the existing moving-mask repair if the outline must follow an object.

### Perform recorded line

A recording fed into the H3 repair graph failed the timing control. One seed left the mouth still. Padding did not fix it. The app uses a dedicated 5090 worker for this operation. It conditions the lower face on the sound. The supplied words are retained for the edit and subtitles. They do not synthesize speech.

Use `perform-line` with [MuseTalk 1.5](https://huggingface.co/TMElyralab/MuseTalk/tree/b32b9e5e6dcb70f4c9206ca35d094a6e9eec5975/musetalkV15) mounted in the RunPod model cache. The worker fetches and checks the pinned [Whisper Tiny](https://huggingface.co/openai/whisper-tiny/tree/169d4a4341b33bc18d8881c4b69c2e104e1cc0af) and [image VAE](https://huggingface.co/stabilityai/sd-vae-ft-mse/tree/31f26fdeee1355a5c34592e401dd41e45d25a493) on first use. All three remain loaded on a warm worker. The 16 kHz mono guide feeds a 200 ms window of speech features per picture. The actual recording replaces the whole mix between the marks, padded with silence to the end mark. Where a soundtrack exists, its rate and channel count set the output format.

For the timing test, use a stationary speaker on a 90-frame silent café take, 896 × 512. Mark [0, 78), box [235, 147, 135, 80]. Compare a PCM line starting immediately with that same line delayed 20 frames, then silence. Compare the mouth at both onsets. Repeat the delayed trial on a 170-frame take with sound and compare decoded samples after the end mark.

The first image inherited an older monitoring module and failed before inference. The corrected `studio-speech-0483afd34330` ran all four trials on one Serverless 5090. Peak sampled device use was 5,252 MiB.

| Trial | Delay | Execution | Execution cost |
|---|---:|---:|---:|
| Immediate | 7.33 s | 26.10 s | $0.014 |
| Delayed | 2.12 s | 5.38 s | $0.003 |
| Silent control | 2.53 s | 5.05 s | $0.003 |
| Delayed on existing soundtrack | 2.99 s | 7.04 s | $0.004 |

The mouth opened earlier for the immediate recording and later for the delayed one. There was some movement even in silence. For each frame, take the mean absolute difference from the silent control in the 104 × 68 grayscale crop at (246, 152). Correlate the first 50 immediate values against 50 delayed values at offsets 0 through 28. The peak was at 20 frames (Pearson r = 0.389). This supports timing sensitivity on one face. It does not establish individual phoneme accuracy or performance on profiles or head turns. The 32 kHz decoded samples matched the supplied files exactly, followed by zeros. Audio after frame 78 on the existing 48 kHz mix differed by at most 6 × 10⁻⁸ on the normalized float scale.

### Replay without another charge

Run `swift test --package-path app --filter ReFrameTests`. To check a private ticket, set `REFRAME_RECORDED_TICKET` to its directory before running the test. Keep the submitted input, response pages and delivered MOV there. The test rebuilds the frozen request, compares the exact graph and files, replays the stream into Studio and checks the bytes and shot clock. Never commit the ticket. This exercises collection without driving the signed app.

## Serverless screening, 28 December 2026

Controlled courtyard, the same styled opening and two adults approaching, 24 fps, seed 2222. New queues had zero minimum workers, a maximum of one and a five-second idle timeout. The short shot used the original clean blocking at 1344 × 768. The long stress test resized the guide to 896 × 512 and repeated the action forward and backward. This tests duration and drift. It cannot establish dialogue, reverse angles or sustained narrative continuity.

| Take | Card | Frames | RunPod delay | Execution | Execution cost |
|---|---|---:|---:|---:|---:|
| Short, first | PRO 6000 | 158 | 259.25 s | 250.57 s | $0.257 |
| Short, repeat | PRO 6000 | 158 | 2.18 s | 247.38 s | $0.254 |
| Short, first | 5090 | 158 | 395.64 s | 393.43 s | $0.207 |
| Continuous | PRO 6000 | 362 | 163.18 s | 131.64 s | $0.135 |
| Continuous | PRO 6000 | 719 | 2.13 s | 218.98 s | $0.224 |
| Continuous | PRO 6000 | 1450 | 2.01 s | 418.60 s | $0.429 |

Execution prices use the observed hourly rates of $1.89 and $3.69. Startup, idle, transfer and other invoice charges are separate. Delivery was checked by digest and full video decode. Visual checks sampled twelve frames per movie. The two short runs on different cards retained the basic blocking. This is a small screening, with no blind preference result. The short worker’s PyTorch counter was below the model footprint. Do not use those readings to predict free memory. The same limitation applies to comparing the continuous worker's allocator numbers against a card's capacity.

**Release decision.** Keep Full scene opt-in. Use the 5090 for lower cost and offer the PRO for speed with the same settings. The continuous worker reached a minute technically, but the 15-second sample showed grid lines, the 30-second set stretched and washed out, and the minute lost an actor and the intended composition. Keep that worker in experiments. Compare non-repeating blocking and the native precision control before changing the limit. Never silently shorten a shot.

## Recheck

Build from the repository root with `docker buildx bake -f pod/images/production.hcl --set '*.platform=linux/amd64' solar-quant`. Run `python -m pytest -q pod/scripts/tests/test_solar_serverless.py` with the script test dependencies and `swift test --package-path app --filter SolarRendererTests`. For a paid comparison use the two tested GPU pools, a separately approved cap, identical retained media and text, the pinned model revisions and one queue per card. Measure the first ticket and an immediate follow-up separately. Keep original receipts and movies outside Git. Test audio locally by adding a recording and a timed impact to a silent take, then comparing presented frame counts and timing with the original.

## Native reference and fused checkpoints

These experiments use the same 158-frame fixture and seed. Do not infer model quality from the precision or the file size. With the same input, the PRO baseline produced the same MP4 digest twice. The 5090 repeat has a different digest. The native reference changes the encoder, base model, sampling implementation and final encode. It is a reference for the whole path, not a precision-only comparison.

| Worker | Delay | Execution | Memory measurement |
|---|---:|---:|---|
| INT8, both adapters, 5090 | 4.82 s | 396.61 s | 31,842 MiB driver peak over 1,929 samples |
| INT8, both adapters, PRO | 12.23 s | 253.66 s | 52,658 MiB driver peak over 1,246 samples |
| Fused INT8, 5090 | 450.24 s | 384.04 s | 31,856 MiB driver peak over 1,749 samples |
| Fused INT8, PRO | 207.38 s | 247.83 s | 51,471 MiB driver peak over 1,218 samples |
| Native BF16, PRO | 313.81 s | 374.40 s | 89.23 GiB PyTorch allocated, 93.11 GiB reserved |

Each driver measurement is a process-independent reading of used device memory at 200 ms intervals on one isolated GPU. It is a sampled peak, not a proof of maximum allocation. The two Comfy runs both reported only 4.27 GiB via PyTorch, so the device measurement is essential. The worker changes its offload policy with available memory. Never extrapolate the PRO reading directly to a 5090.

At these rates, fusing INT8 saved about $0.007 of execution on the 5090 versus its measured repeat and less than a cent on the PRO. Neither card gained a clear advantage across both cost and delivery time. Both actors approached in the sampled pictures, but the space between them changed. That result favoured the two-adapter recipe on the original ComfyUI worker. The 29 December native comparison above supersedes it for short Studio jobs. A smaller file on its own says nothing about picture quality or first-use latency.

### Reproducing the workers

Build from the repository root using the individual targets in `pod/images/production.hcl`. Use only isolated queues, one GPU, minimum zero, maximum one and a five-second idle timeout. Review the account rate and a combined budget before submitting any paid jobs. The screening used the code-only images below in `ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit`. Model weights live in separately gated Hub repositories. A local rebuild is a new artifact until verified.

- `solar-quant` used `studio-quant-85edeedbcd41` with `SOLAR_MODE=fused-int8` on both cards. Run the same short job twice and retain the receipt, delay, execution, peak device usage and movie digest for each. Compare the guide, opening, final pose and motion, including differences between GPUs.
- `solar-native` used image `studio-solar-native-9d6137dda310` and [the BF16 reference snapshot](https://huggingface.co/RationallyPrime/h3-solar-short-bf16/tree/1c04bcd7fe9c0a032ec0741f1721a526fbcfb9ed). Submit the same 1344 × 768, 158-frame request as for the short worker. The official model files are linked into a temporary local layout. The index is rewritten there and the native renderer uses PyTorch SDPA. It runs without a Comfy server. Qwen and conditioning took 89.29 s, loading and merging the 312 adapter targets took 26.44 s, and four sampling steps took 237.74 s. The model produced a complete silent movie with both actors in the sampled frames.
- `solar-fusion` used `studio-fusion-edc4c5b7b70c` with [pruned BF16 and both adapters](https://huggingface.co/RationallyPrime/h3-solar-fusion-source/tree/6a84d2ec7f5a4aa0c4e46f49ca0fc3d166915ec0). This is a maintenance operation, never a shot. Only the operator supplies the `uploads` map of precision to temporary Xet upload ticket, with `token` and Unix `expires`. Keep accounts and credentials out of the job. The operator verifies the returned SHA-256 and size before registering each file, pinning the matching encoder and VAE, and reading the published headers back. Both files together took 244.5 seconds of execution. No model passed through the Mac.
- `solar-serverless` with `SOLAR_MODE=fused-int8` or `fused-nvfp4` uses `studio-solar-9659d9760fd8` with [INT8](https://huggingface.co/RationallyPrime/h3-solar-short-fused-int8/tree/c6ad4b0985e0ff6b24738ef57a5fa3c8c88846c7) or [NVFP4](https://huggingface.co/RationallyPrime/h3-solar-short-fused-nvfp4/tree/2dc31b923c05d36e53a3ec5ae9b98406a9d04a06). Never apply the adapters again. The paired transformer files are 20,970,379,696 and 12,528,636,880 bytes. The INT8 header matched all 932 stock keys, shapes and types.

### Fusion checks

The converter applies both rank-384 deltas in FP32, maps Q/K/V to their correct rows, swaps the feed-forward halves into gate/value order and leaves the refiner at BF16. Only 200 main block matrices are quantized. Check the layer coverage and both output formats with `python -m pytest -q pod/render/tests/test_solar_fusion.py` in an environment with torch, safetensors and comfy-kitchen 0.2.41. The tests use tiny matrices. Screen the actual picture separately.

### Repairing a handoff

The [ReFrame cache](https://huggingface.co/RationallyPrime/h3-reframe-int8/tree/02e3d2eb805e9e782c3ead3281f020974878a33d) paired [ReFrame](https://huggingface.co/VoidEclipseAI/MiniMax-H3-ReFrame-VideoInpainting-LoRA) and Pika Flex Ref2VA at strength 1 with pruned INT8, Qwen, video VAE and audio VAE. The isolated PRO worker was `studio-reframe-e33bc03dc507`. The `reframe-serverless` build target reproduces the fixed graph. It accepts the picture-only rough cut as `structure.mp4`, a shot with the repair description, and `rectangle` as [x, y, width, height, first, endExclusive]. Each side must land on the 32-pixel grid. A cell is editable for the complete temporal group touched by the requested frames. The returned movie is the repair window. It cannot stand in for the complete original.

In the 896 × 512 café test, the mug floated after a handoff. Use 39 frames (source 113 through 151), retaining the first 13 as context. Paint the missing area grey from local frame 13. Include the cup and the receiving fingers. Expand by one cell into the unpainted image, clamping at the picture boundary. Here the editable rectangle was [320, 320, 288, 192, 13, 39]. Direct the receiver to keep the palm under the mug and move it to the right. Use six res_multistep evaluations with the simple schedule, seed 9103. The job took 461.98 s in queue and 29.51 s executing, with 41,619 MiB peak device memory. Paste only the repair region over frames 126 through 151 with a 22-pixel edge blend and copy the original audio stream.

Review of all 26 repaired frames and the adjacent cut showed sustained contact replacing the visible air gap. The full export retained 481 frames and the source audio stream hash. This one success does not establish arbitrary prop replacement. Studio’s existing moving-region repair and this separate ReFrame test are distinct paths.

### Changing one costume

Using the same ReFrame recipe, edit only the final 39 frames of the 1344 × 768 courtyard (119 through 157). Fill the 96 × 64 area at (480, 288) above the left actor’s forehead with grey. Request a red knit cap and allow the larger [448, 256, 160, 128, 0, 39] rectangle to change. Composite only that area with a 22-pixel blend on all four edges. The other actor lies entirely outside it. The PRO job took 4.45 s in queue and 57.27 s to execute, with a 41,875 MiB peak. Inspection of all 39 crops showed the cap staying on her head. The actor moved very little. A moving head crossing another person needs its own test.

### Studio round trip

`SolarBlockingTests` starts from a synthetic shot in a temporary project. It exports and reopens a 22-frame clean 896 × 512 Blockout movie, keeps the first frame and rebuilds the job from the retained inputs. The 5090 queue accepted this exact payload with a 10.25 s delay and 53.58 s execution. Replaying its stream pages through Studio’s `ServerlessMovie` collector reproduced the delivered bytes, 22 frames and exact 24 fps clock.

For a new controlled run, set `SOLAR_TEST_OUT` to a new, private file outside Git and run `swift test --package-path app --filter SolarBlockingTests`. Submit that JSON as the job input to a short worker with the applicable approval. Keep the stream responses as zero-padded `page-*.json` and the verified `shot_0001.mp4` together. Set `SOLAR_RECORDED_TICKET` to the folder and run that same test for the collection check. Neither test submits work on its own.
