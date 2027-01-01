# Choosing a GPU for an H3 shot

Prefer the 5090 when the requested shot fits with room to spare. Keep the filmmaker’s framing, references, sound and quality settings intact. Use a verified RTX PRO 6000 configuration for heavier or uncertain jobs. If neither path has evidence, record the gap. Matched runs on both cards are useful for comparing delivery time and billed cost. The 5090 can establish its own capacity.

[Automatic routing](../../app/Sources/ConceptStudio/Production/NativeH3Shot.swift) sends a one-beat request to the native 5090 worker when [its expected memory fits](#the-rule-studio-uses). **Maximum quality** keeps the 96 GB BF16 path. [Studio](../../app/Sources/ConceptStudio/Compute/StudioSession+HubRender.swift) freezes the chosen checkpoint before submission. See [the Serverless measurements](NATIVE-H3-INT8.md#production-routing-checks--25-december-2026) for the current BF16 Flash encoder and real transfer times. The dedicated-pod table below used the earlier encoder.

The higher-grid screening used 768 × 1344, six pictures and 4,200 saved tokens. Full 30-step at 124 frames used one head group and 26.58 GiB. At 243 frames eight groups used 28.11 GiB. The same eight groups at 362 frames used 31.055 GiB, leaving just 310 MiB free. It finished, and it sets the limit below. Only the portrait orientation was measured in that test.

## The rule Studio uses

Memory decides. [NativeH3Load](../../app/Sources/ConceptStudio/Production/NativeH3Capacity.swift) estimates the whole-card peak from the thousands of rows `R` in one transformer call. `R` adds the video, both sound channels, the prompt, the saved reference tokens and the vision rows.

| Attention | Estimated peak, GiB | With Pika Flex |
| --- | --- | --- |
| One group | 20.4 + 0.1232 R | 1.8 more |
| Eight groups | 20.3 + 0.0915 R | 1.8 more |

Reading the prompt and pictures takes 16.9 GiB plus 0.53 for every thousand vision rows. The larger of the two stages counts. Studio splits attention into eight groups once the unsplit estimate passes 29.84 GiB. A take goes to the PRO when the estimate passes **31.25 GiB**. The fullest take to finish peaked at 31.06, and that card had 31.36 to give.

The lines match every finished take in this guide and in [the Serverless measurements](NATIVE-H3-INT8.md) to within about half a GiB. There is no longer a 2 GiB reserve. Sizes, lengths, speeds and picture counts have no limits of their own.

**If a take runs out of memory,** record its size, length, reference tokens, vision rows, speed and the reported peak here. Then lower the limit or refit the line it contradicts, and add the take to `memoryDecidesWhatFits`.

## What fit on 25 December 2026

All 12 combinations completed on one dedicated RTX 5090 reporting **32,607 MiB**. The study aimed to leave **2 GiB** free. That allows a sampled peak of 30,559 MiB on this device. Compare the 362-frame RefPack runs against the eight-group control to isolate the cost of adding pictures.

Memory columns show whole-card GiB. “Read” covers text and picture encoding. “Generate” covers sampling. “Decode” covers the video VAE. “Peak” covers every stage, including model loads, audio, saving and verification. Worker time is in seconds.

| Frames | RefPack tokens | Total rows | Head groups | Read | Generate | Decode | Peak | Free | Worker s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 124 | 0 | 26,459 | 1 | 17.01 | 23.41 | 3.87 | 23.41 | 8.44 | 125.20 |
| 124 | 1,400 | 29,275 | 1 | 18.40 | 23.80 | 3.89 | 23.80 | 8.04 | 147.88 |
| 124 | 2,800 | 32,091 | 1 | 22.52 | 24.18 | 3.93 | 24.18 | 7.67 | 170.65 |
| 124 | 4,200 | 34,907 | 1 | 28.81 | 25.20 | 3.95 | 28.81 | 3.03 | 196.18 |
| 243 | 0 | 51,355 | 1 | 17.01 | 26.53 | 3.89 | 26.53 | 5.31 | 239.20 |
| 243 | 1,400 | 54,171 | 1 | 18.40 | 27.15 | 3.93 | 27.15 | 4.69 | 273.75 |
| 243 | 2,800 | 56,987 | 1 | 22.52 | 27.34 | 3.95 | 27.34 | 4.50 | 302.38 |
| 243 | 4,200 | 59,803 | 1 | 28.81 | 27.75 | 3.99 | 28.81 | 3.03 | 342.88 |
| 362 | 0 | 76,251 | 1 | 17.01 | 29.58 | 3.93 | 29.58 | 2.26 | 391.64 |
| 362 | 0 | 76,251 | 8 | 17.01 | 27.10 | 3.93 | 27.10 | 4.75 | 404.19 |
| 362 | 1,400 | 79,067 | 8 | 18.40 | 27.64 | 3.95 | 27.64 | 4.20 | 448.00 |
| 362 | 2,800 | 81,883 | 8 | 22.52 | 27.73 | 3.97 | 27.73 | 4.11 | 488.14 |
| 362 | 4,200 | 84,699 | 8 | 28.81 | 28.09 | 4.01 | 28.81 | 3.03 | 533.87 |

- **124 and 243 frames.** Keep attention together for these measured loads. Each left at least 3.03 GiB free.
- **362 frames without references.** Both controls passed. Eight groups saved 2.48 GiB and took 12.55 s longer (3.2%). Prefer the faster unsplit run if the reserve allows it.
- **362 frames with references.** Use the measured eight-group results. The unsplit control had only 271 MiB beyond the reserve. The first 1,400 tokens raised the sampled generation peak by 408 MiB at 124 frames and 637 MiB at 243. That risk prompted grouping. The three unsplit reference cases remain untested.
- **4,200 tokens at every length.** Reading the pictures peaked at 28.81 GiB. At 362 frames generation reached 28.09 GiB and video decode 4.01 GiB. Neither finer attention groups nor extra VAE tiling would reduce that encoder peak. The [native decoder](h3_components.py) already blends a 3 × 6 grid of overlapping 256 × 256 tiles at this resolution, uses overlapping time windows and streams frames to the CPU. The outer tiling switch was off.

We used one fresh process per configuration and one seed throughout. Both 362-frame controls came from earlier runs on the same pod with matching settings and input. We checked the compiled sets by digest, verified the actual attention calls and finite outputs, and decoded each movie and stereo track in full. The GPU trace targeted 100 ms between samples. The 362-frame run with 1,400 tokens had one 7.64 s gap during sampling. All reported peaks are observed readings and can miss short spikes.

## What the RefPack already encodes

Each [picture entry](custom_nodes/ComfyUI-H3Forge/h3forge/refpack_set.py) stores a VAE latent and the corresponding pixels. The [worker](h3_int8.py) reuses the latent directly. All nine runs with pictures skipped both `load_encoder` and `references`, the input VAE stages. The same compiled file digest was verified at all three lengths for each set.

“Read” is the separate Qwen step. It combines picture information with the current prompt. At six pictures Qwen saw 4,393 rows (145 text, 4,200 vision, 48 labels and delimiters). The 4,200 saved reference tokens enter generation separately. The head groups in the table only affect generation. The separate test below changed Qwen attention while keeping every input row.

## Qwen attention on the 5090

**Try BF16 Flash first for a complete render.** With six pictures it reduced the encoder's observed peak by 9.69 GiB and median time by 3.65 s (42%). All five new methods finished within 0.05 s of each other on median time. Keep the earlier table for routing until a full render verifies the change. For example, generation alone already reached 28.09 GiB at 362 frames with six pictures.

| Qwen language attention, 4,200 saved tokens | Median s | Time range s | Peak MiB | Difference from Flash |
| --- | ---: | ---: | ---: | ---: |
| Earlier FP32 math | 8.743 | 8.699–8.904 | 29,504 | Unavailable |
| PyTorch Flash BF16 | 5.097 | 5.070–5.108 | 19,584 | Reference |
| cuDNN BF16 | 5.082 | 5.059–5.099 | 19,584 | 0.54% |
| FlashInfer FA2 BF16 | 5.076 | 5.060–5.092 | 19,724 | 1.63% |
| SageAttention 2 INT8/FP8 | 5.056 | 5.013–5.073 | 19,584 | 26.61% |
| SageAttention 3 FP4 | 5.052 | 5.041–5.055 | 19,584 | 127.48% |

We reused the three previous six-picture FP32 measurements. Those fresh processes kept no encoder outputs. The new comparison used a second dedicated 5090 with the same memory capacity, Torch 2.10.0, CUDA 13.0 and the same NVFP4 Heretic file, prompt, negative and compiled packs. It kept Qwen loaded. Each new case had one initial pass and three timed repeats with CUDA synchronization. The table reports the median and range of the repeats, and the maximum whole-card reading across all passes. Sampling targeted 50 ms here and 100 ms in the earlier renders. Times cover positive and negative conditioning and exclude loading the model. First-pass Flash took 5.89 s.

We held the vision branch on BF16 Flash throughout the new tests. The language branch used 64 query and eight key/value heads of width 128, with causal attention. We cast attention inputs to BF16 and restored the output to FP32. The packed projection path stayed unchanged. We checked all 50 language calls for each prompt and all 162 vision calls for six pictures. FlashInfer used a prebuilt SM120f ragged batch of one. Sage 2 used per-warp INT8 queries and keys with FP8 values. Sage 3 required expanding the key/value heads. It gave a large discrepancy on a short synthetic input, so we measured it separately on the largest case only.

Difference is the relative L2 distance between the positive prompt embeddings and Flash. It measures disagreement, not picture or sound quality. No new video was generated. With zero, two and four pictures Flash peaked at 17,304, 18,104 and 18,824 MiB respectively. The other methods tested across those loads were within 0.03 s of Flash on median time.

## Count the work before choosing

1. Resolve the actual canvas and aligned frames. Use the [window selection](../../app/Sources/ConceptStudio/Production/ShotRefPackWindows.swift), including references carried across overlaps. Read the saved tokens for the selected entries. Keep missing counts unknown even when a display total substitutes zero.
2. Count the complete [text and vision input](h3_components.py) with the pinned tokenizer and actual labels. Add the selected [reference rows](native_h3.py), generated video and both audio channels once each. Retain the encoder input length separately. A total row count alone cannot predict both peaks.
3. Match the model files, device, precision, guidance, adapters, memory settings and each window’s shape. For this staged worker take the highest peak across stages and windows. Compare it with device memory less the reserve. Prefer unsplit attention when verified to fit. Grouping can help when generation sets the peak. Check the encoder first when references dominate.
4. Estimate sizes between and beyond the measured ones with [the rule below](#the-rule-studio-uses). Keep other adapters, motion RefPacks and overlapping multi-window work on their established routes, because this worker refuses them.

For this one-window study the three compiled sets used the first two, four or six of the same six 640 × 1120 stills. Each added 700 saved RefPack tokens, 700 vision rows and eight label and delimiter rows. The prompt used 145 rows. For aligned frames `F = 17k + 5`, the video had `(5k + 2) × 35 × 20` rows. Audio had `2 × round(F × 40 / 24)` rows. These ratios apply to the tested inputs.

At 243 frames with two stills the check is `50,400 + 810 + 145 + 1,400 + 1,400 + 16 = 54,171`. The [archived text-only job](NATIVE-H3-INT8.md#what-the-cpu-checks-establish) had 195 text rows and a different total.

## Repeating the comparison

- Use the [four pinned files](h3_int8_weights.json) for Singularity Ref2VA V2 INT8 ConvRot r2, Heretic NVFP4, INT8 video VAE and FP32 audio VAE. The test used PyTorch 2.10.0 with CUDA 13.0, comfy-kitchen 0.2.41 and staged model loading. Hold the prompt, seed, 640 × 1120 canvas (0.7 MP), 24 fps, 32 kHz stereo and compiled sets fixed across lengths. No adapters.
- Keep ER SDE, SGM Uniform, FETA, NAG-lite, eight feed-forward chunks and `PYTORCH_ALLOC_CONF=expandable_segments:True`. The [experimental attention path](NATIVE-H3-INT8.md#attention-comparisons-on-the-5090) used seven dense DeCo NVFP4 steps followed by 23 sparse Sol steps (tau 1.3). One group processes all 56 heads. Eight groups split those heads seven at a time in both kernels. Verify 350 DeCo and 1,150 Sol block calls, or 2,800 and 9,200 individual group calls. The standard CLI does not include the private kernels.
- Time the worker from the prepared request through model loading, encoding, sampling, decoding, saving and verification. Weights were on local disk. This excludes pack creation and reading, pod startup, staging, queueing, idle time and delivery. At the test pod rate of $1.39/hour the longest worker run cost about $0.21 in compute alone.
- For [serverless comparisons](../../app/docs/BLACKWELL-RUNTIME.md), verify the actual worker, cold and repeat delivery times, retries and billed cost per accepted second of footage. A lower hourly rate alone cannot establish a lower final bill. Keep picture and sound review separate from technical success. Preserve private media, requests, measurements and tensors outside Git.
