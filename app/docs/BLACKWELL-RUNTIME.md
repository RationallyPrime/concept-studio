# Faster H3 and LTX-2.5 takes on Blackwell

**Proposed experiment · 18 December 2026.** The director should be able to make another take sooner with the same controls, sound and recoverable project. Keep every repeatable speedup that preserves the contract. There is no minimum percentage gain. Measure lower cost separately from lower latency. The two can move in opposite directions.

## Start with the existing worker

Both [H3](../../pod/scripts/render_serverless.py) and [LTX](../../pod/scripts/ltx_serverless.py) use `render_serverless.render`. It starts an isolated Comfy process per job and releases models before delivery. A second request on the same provider worker still pays process startup. [Studio](../Sources/ConceptStudio/GPU/RunPodServerless.swift) currently configures zero minimum workers, one maximum and a five-second idle timeout. How often does a second request arrive while the worker is still alive?

The [16 December screening](SERVERLESS-RENDER.md#16-december-2026--worker-screening) used synthetic inputs on BLACKWELL_96. The provider reported queue delay and execution separately. The worker’s three phase timers sit **inside** execution. All values below are seconds, rounded. Small residuals include uninstrumented overhead.

| Take | Queue | Execution | Stage | Render | Stream |
| --- | ---: | ---: | ---: | ---: | ---: |
| LTX text, 121 frames, 512 × 960 | 18.929 | 58.756 | 25.806 | 32.558 | 0.311 |
| Identical request on that worker | 2.017 | 55.798 | 25.290 | 30.151 | 0.280 |
| H3 Ref2VA with synthetic buoy, 124 frames, 768 × 448 | 121.252 | 101.880 | 0.006 | 100.684 | 0.729 |

The two LTX outputs had the same digest. These three observations locate work to investigate. They cannot establish a typical speedup, cache state or model quality.

**First LTX question.** Why did staging consume 45.3% of repeat execution with no external assets? In `_link_verified_entries` count bytes read and time the resolved blob-name branch, flat-file SHA-256, filesystem access and linking separately. Trace inventory and validation too. If flat-file hashing dominates, compare verified content-addressed staging on an immutable snapshot. Bind reused verification to revision, digest and immutable object identity. Revalidate mutable files. Prove a wrong digest, replaced mount, changed bytes and interrupted verification still fail closed. If hashing is cheap, follow the measured time elsewhere.

**First H3 question.** How much of the 100.684 seconds comes from process startup, model loading, transfer or actual denoising? Instrument those phases before proposing a kernel. Treat queue delay as a separate deployment problem.

## First benchmark session

1. **No spend.** Use [the LTX text fixture](../../pod/scripts/tests/ltx-text-take.json), the [frozen H3 graph](../Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json) and [worker tests](../../pod/scripts/tests/test_render_serverless.py). Check the original screening recipe before claiming a reproduction. Freeze the actual validated input, model, adapter and output settings by digest. Build an asset-free FL2VA control. Use the synthetic buoy case for Ref2VA. Verify both success and corrupt-input rejection before renting.
2. **One approved device.** Start with the current 96 GB control. Run the production image and an instrumented build of the same source. Establish measurement overhead. Time a fresh worker, a repeat on that worker and a deliberately resident model as separate cases. Prove worker and process identity from observations. Record cache hits and first-use compilation. Count failed attempts, evictions and OOMs.
3. **One change.** Compare the same input under baseline A and candidate B. Randomise paired order with both AB and BA represented. Start with three matched seeds per workload. Repeat pairs in separate blocks and on fresh workers when the result is close to noise. Keep identical schedules, precision, initial noise, adapters, controls, graph, driver, shape and GPU except for the declared variable. Include realistic gaps between submissions as well as bursts.
4. **Decision.** Report median paired seconds saved, paired speed ratio and a 95% interval from independent paired blocks. Publish individual samples for tiny runs. Report tails only with sufficient observations. When the interval includes zero, mark inconclusive and add pairs within the approved cap. Keep a measured local win as such even if the complete take remains unchanged. Show user-visible and cost tradeoffs before changing defaults.
5. **Integration checkpoint.** Deliver a representative take to the Mac through the real client, decode both streams, reopen the project, reuse settings and verify recovery. Preserve a working baseline for rollback. Land each independently useful improvement before testing combinations against both that baseline and the original.

### Repeatable starting point

From the repository root with the pod test environment active, run the existing offline contract checks before the first paid comparison.

```sh
(cd pod/scripts && python -m pytest -q tests/test_ltx_serverless.py tests/test_render_serverless.py)
```

For the first pair, replay the same frozen LTX text request twice per worker. Compare a worker running today's verifier with a separate worker running the candidate on the same hardware and snapshot. Compare first requests to first requests and repeats to repeats. Capture bytes read from each file, page cache state where measurable and provider worker identity. Repeat with the same expected digest and deliberately altered synthetic bytes in a writable test copy. Any accepted corruption rejects the change. Keep timing comparisons on clean inputs. Include realistic re-arrival separately so a synthetic burst cannot dictate production policy.

For each track publish these columns, with a link to the raw timing rows.

| Route, device, checkpoint, kernel, worker state | Matched pairs | A median s | B median s | Paired Δ s (A − B) and interval | Peak GiB | Bill / accepted second | Quality and decision |
| --- | ---: | ---: | ---: | --- | ---: | ---: | --- |
| LTX repeat, existing verifier vs candidate | 0 | — | — | Unmeasured | — | — | Pending |
| H3 Ref2VA, phase profile before optimisation | 0 | — | — | Unmeasured | — | — | Pending |

## Workloads and controls

| Track | First case | Expand after a clean result |
| --- | --- | --- |
| LTX-2.5 | Same distilled INT8 ConvRot text take as above, 24 fps | Draft and both stages separately, first/last keys, Ingredients, Pixel 2×, sound and a trained adapter |
| H3 FL2VA | Production pruned BF16, 124 frames at 24 fps, text only with no adapters or guide inputs | First/last keys, native landscape, retained latent and refinement |
| H3 Ref2VA | Production [reference checkpoint](../Sources/ConceptStudio/Production/TakeRequest.swift), same buoy RefPack | Multi-reference scene, long window handoff, NAG, FETA, Union, masked repair and original sound |

Inspect the [worker pins](../Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift) and actual loaded tensors. A managed INT8 file in [weights.txt](../../pod/images/render/weights.txt) cannot establish the serverless model precision. Separate changes to quantisation, distillation, step count or conditioning into quality comparisons. A warm H3 kernel test should hold attention outside the measured operation fixed and omit optional adapters and references.

## Candidate order

| Change | Compare and retain evidence |
| --- | --- |
| Staging and completion | Instrument as above. Independently measure the latency of history polling versus an event-driven completion signal. Verify cancellation and missed-event recovery. |
| Worker reuse | Keep the graph intact. Compare one-shot child, resident child with cold weights and resident weights. Run A → different B → A with distinct assets, seeds, adapters and a cancellation. Confirm no prompts, adapters, files, credentials or latent state cross jobs. Count idle cost and cache misses. |
| Specialised execution | Keep Studio's validated request and result format. Start with LTX text on [Lightricks' pipeline](https://github.com/Lightricks/LTX-2/tree/main/packages/ltx-pipelines), then the simplest FL2VA case using [MiniMax's published inference code](https://github.com/MiniMax-AI/MiniMax-H3). Verify checkpoint conversion, joint audio and scheduler parity explicitly. Compare against the best resident Comfy result. Leave unproved controls on the existing worker. |
| Memory and kernels | Profile actual CUDA dispatch and transfer bytes. Compare dynamic placement, resident weights and planned layer transfers one at a time. Test fused quantised linear operations, dense attention with the sparse path unchanged, compilation, then CUDA Graph replay per shape. Include build and capture time, graph misses, workspace growth and break-even reuse count. |
| Hardware fit | Replay unchanged jobs on each eligible SKU. Probe text encoding, sampling, VAE decode and finishing peaks. A card qualifies for the workloads it actually completes, with measured headroom for temporary allocations and realistic shape changes. |

## Which Blackwell cards?

Use the existing 96 GB worker as a control. Investigate the [RTX PRO 5000 Blackwell 48 and 72 GB](https://www.nvidia.com/en-us/products/workstations/professional-desktop-gpus/rtx-pro-5000/) as whole cards. The [RTX PRO 5500 84 GB](https://www.nvidia.com/content/dam/en-zz/nvidiaweb/products/workstations/professional-desktop-gpus/rtx-pro-5500/workstation-datasheet-rtx-pro-5500-we-nvidia-us-5513311-web.pdf) is another capacity option. The 18 December RunPod snapshot listed a whole 48 GB 5000 without stock and neither larger SKU. Recheck stock, price and eligible CUDA versions at booking.

The first available intermediate trial was a [48 GB hardware partition](https://www.runpod.io/gpu-models/pro-6000-mig-48gb). Test a short LTX draft first. Keep partition results separate from a whole card. The 48 GB serverless pool also included Ada devices. Log actual GPU, partition, SM count, compute capability, clocks, available memory and dispatched kernels. Check endpoint creation, readback and rate lookup together before proposing a route. Use a dedicated device for kernel attribution and the real queue for delivery latency.

At the observed serverless rates of $1.89 and $3.69 per hour, the partition breaks even at about 1.95 times the billed duration for equal accepted output. Compare actual charges including startup, idle, transfer, failures and retries. Check latency against the director’s workflow even if the bill falls.

## What to report

For each run retain a sanitised manifest with anonymised worker and process IDs, source and image digest, model and graph hashes, environment, hardware, seed, dimensions, frames, precision by component, sampler, attention and cache state. Keep raw job inputs and private media outside the public report.

- **Director's clock.** Submit to verified, playable take, measured at the client. Break out provider delay, staging, rendering, streaming, transfer and local verification without double counting overlapping spans.
- **Device clock.** Time GPU work with CUDA events at boundaries, avoiding a synchronisation every step. Record per-stage wall time, host peak RSS, GPU allocated, reserved and whole-device peak memory, offload bytes and step distribution. Report seconds by checkpoint and kernel with missing cells marked unmeasured.
- **Cost.** Sum provider charges for every attempt and divide by accepted finished seconds. Report the raw bill and failure count. Keep estimates identified.
- **Quality.** Verify duration, frames, aspect, colour, audio alignment, output checksums and retained-latent round trips where supported. Compare decoded output for deterministic paths. For numerical changes, inspect matched clips blind at normal speed with sound, including identity, flicker, seams, prompt adherence and timed gestures. Record regressions and uncertainty.

**First deliverable** · A matched LTX staging comparison with a corrupt-weight control, plus an H3 phase profile. Publish the two tables and the next smallest justified change. Keep the public route unchanged until an approved screening passes.
