# Full scene in ConceptStudio

Use **Staging → Follow the blocking → Full scene** for a directed H3 shot. Studio retains the clean, unannotated Blockout movie and any chosen opening picture, resolved at the shot canvas. The same picture well accepts an imported picture, a kept generation or the previous shot’s last frame. A changed take must keep its original inputs on replay. Never send an arbitrary graph from a project to this queue.

## What to send

The request has a six-field shot description under `graph` (width, height, frames, seed, summary and description) and `assets` named `structure.mp4` and optionally `first.png`. Each file has a SHA-256 digest, byte count and either inline base64 or an immutable private Hub URL. Studio reviews the cost, checks access, stages large files with consent and retains the queue and job receipts for Stop and Collect. The worker checks media, builds its own graph, and streams a single picture-only movie with size and digest. No audio file or cast recording travels with it. A local sound mix becomes a new take.

The production recipe uses [SolarRenderer](https://github.com/Enderfga/SolarRenderer/tree/fa8e6f18695552c9d9a999996b7d44db2cf11d69/comfyui) on the pruned Ref2VA INT8 base. Both adapters use strength 1 with four evaluations and held silence. The runtime starts ComfyUI locally for each job. The [short cache](https://huggingface.co/RationallyPrime/h3-solar-short-int8/tree/6f7b3a178cfd1d45e64401ea6fbda2e44af88335) and [continuous test cache](https://huggingface.co/RationallyPrime/h3-solar-long-int8/tree/a8f89e7954d275de90505f6a54689909818ffebb) each carry five files totalling 50.17 GB. They share the transformer, Qwen encoder and video VAE. Only the matching pair of adapters differs. The worker checks the inventory hash, mounted sizes and named blob hashes. It fetches a 103 KB encoded silence reference at the pinned source revision and verifies its SHA-256.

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

Build from the repository root with `docker buildx bake -f pod/images/production.hcl solar-serverless`. Run `python -m pytest -q pod/scripts/tests/test_solar_serverless.py` with the script test dependencies and `swift test --package-path app --filter SolarRendererTests`. For a paid comparison use the two tested GPU pools, a separately approved cap, identical retained media and text, the pinned model revisions and one queue per card. Measure the first ticket and an immediate follow-up separately. Keep original receipts and movies outside Git. Test audio locally by adding a recording and a timed impact to a silent take, then comparing presented frame counts and timing with the original.
