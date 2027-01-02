# Native H3 runtime size

The three [build targets](Dockerfile) repackage the screened Linux amd64 workers without downloading models. Each role has its own [production image pin](../../../app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift). The three workers share the system and Python layers. The two 5090 roles take their worker code from this checkout, passed as the `source` build context. Changing the final role does not rebuild those files.

## Original layers

The [native image assembly](../../render/NATIVE-H3-IMAGE.md) starts with a ComfyUI serverless image. Its 3,755,056,302-byte system Python layer and 939,133,032-byte render environment occur once per image. Registry layer digests match across the native encoder, renderer and combined worker, the H3 PRO image and the LTX image. A shared host can cache identical blobs. Do not multiply these numbers by the number of endpoints to infer network traffic.

The separate RefPack builder uses a trainer parent. Its amd64 image contains 7,492,563,921 bytes of compressed layers and neither of these two blobs. The PRO and LTX handlers still start ComfyUI. Their dependency requirements need separate tests. Neither the native exclusions nor a CPU import test establishes a minimum for them.

The system layer contains 6.929 GB of regular files. Its approximate 3.755 GB compressed breakdown in decimal MB follows.

| Group | MB | Native decision |
| --- | ---: | --- |
| NVIDIA GPU libraries | 1,975 | Keep the linked CUDA, cuDNN, NCCL, cuSPARSELt and NVSHMEM libraries |
| Torch family and Triton | 859 | Keep the pinned GPU runtime on all three roles |
| ComfyUI frontend, documentation and templates | 441 | Remove, including 408 MB of sample media |
| OpenCV and its two library directories | 106 | Remove from the native path |
| Earlier comfy-kitchen | 45 | Remove the shadowed wheel contents |
| Other Python packages and archive overhead | 329 | Remove the notebook UI, PyAV and selected duplicates |

[First Linux build](https://github.com/RationallyPrime/concept-studio/actions/runs/52188050993) at `5bb34052` retained a 3.080 GB shared Python layer. The encoder was 3.793 GB total, the renderer and standalone 3.927 GB each, down from 5.612 GB. These totals precede the additional OpenCV and temporary wheel cache removals. Compare the new CI manifest totals directly. Recompression changes sizes even where file contents are identical.

The second environment contains about 443 MB of NVIDIA video effects, 197 MB of example media, 70 MB each of comfy-kitchen and bundled FFmpeg, and a cached 46 MB wheel. The native handler uses the system FFmpeg binaries and resolves comfy-kitchen 0.2.41 from the 258 MB native layer. The latter also provides Transformers, Diffusers, CUDA Python and CUTLASS DSL. Both 5090 targets retain the compiled DeCo exports. The 4090 uses Torch Flash for Qwen and omits the exports and their CUTLASS DSL and TVM support. All three roles import the H3 pipeline and validate prompts with the pinned tokenizer, including when a renderer receives prepared conditioning.

## Reproduce

Read the current workers before changing any dependency. These commands use a disposable local OCI directory. The complete split manifest is about 5.61 GB. The commands never submit a job.

```bash
cd pod/images/native-h3
source_dir=$(mktemp -d)
source_image=$(awk '$NF == "split" && $1 == "FROM" {print $2}' Dockerfile)
skopeo copy --preserve-digests "docker://$source_image" "oci:$source_dir:split"
manifest="$source_dir/blobs/sha256/${source_image##*:}"
for i in 3 18 33; do
  digest=$(jq -r ".layers[$i].digest" "$manifest")
  python3.12 inventory.py "$source_dir/blobs/sha256/${digest#sha256:}" > "$source_dir/$i.csv"
done
```

Compare each printed SHA-256 to the corresponding manifest digest. File bytes count regular file contents. Package estimates charge progress through the gzip stream to the preceding file, including read-ahead and tar headers. Small adjacent entries can be misattributed. Only the whole compressed layer sizes are exact.

Use a Linux amd64 Buildx builder with OCI export support. The [PR check](../../../.github/workflows/native-h3-image.yml) builds all three targets and sums the sizes in each exported manifest. To exercise one target locally with no model mount, run the following from this directory.

```bash
docker buildx build --platform linux/amd64 --target encoder --build-context source=../../.. --progress plain --load -t native-h3:encoder .
```

Each build [checks](check.py) the role’s files, imports the packaged handler and SDK, verifies the tokenizer and exercises FFmpeg and ffprobe with networking disabled. The input images remain necessary on the build host. A clean final stage keeps removed files out of the deployment.

## RunPod Serverless screening

The [published Linux build](https://github.com/RationallyPrime/concept-studio/actions/runs/52198824915) reduced compressed layers from about 5.612 GB per image to 3,640,563,477 bytes for preparation, 3,775,000,984 for rendering from prepared inputs and 3,775,001,249 for standalone rendering. Each registry manifest was checked anonymously by digest. These figures exclude model weights.

Use the same private six-picture RefPack input (4,200 reference tokens), seed, 640 × 1120 canvas and 124 frames at 24 fps. Keep 30 ER SDE steps with seven DeCo and 23 Sol steps, unsplit attention and retained latents. Use the [same model pins and pools](../../render/NATIVE-H3-IMAGE.md#separate-model-caches) on both arms. Submit once from idle and immediately again. Match RunPod worker IDs and check the in-process cache independently. The renderer receives an existing preparation, so its time excludes encoding.

Seconds in each cell are **provider delay / execution / observed total**. Start at the first submission attempt. Stop at the checked upload receipt for the encoder, before Hub registration, or the first playable local movie for the 5090. Retrieval overlaps execution. Endpoint creation is excluded.

| Role | Image | First | Immediate follow-up | Same worker |
| --- | --- | ---: | ---: | --- |
| 4090 encoder | original | 69.2 / 35.4 / 107.5 | 0.2 / 5.6 / 9.0 | yes |
| 4090 encoder | smaller | 169.3 / 26.9 / 244.0 | 2.9 / 5.2 / 11.8 | yes |
| 5090 prepared | original | 30.4 / 167.8 / 200.6 | 2.2 / 154.6 / 158.3 | yes |
| 5090 prepared | smaller | 132.3 / 168.2 / 302.6 | 33.3 / 175.3 / 209.0 | no |
| 5090 standalone | original | 75.2 / 239.2 / 315.4 | 2.7 / 183.2 / 188.9 | yes |
| 5090 standalone | smaller | 175.3 / 212.7 / 425.8 | 2.3 / 199.8 / 205.6 | yes |

The originals had idle workers. The new endpoints had no ready workers. Two HTTP 409 refusals each preceded the first accepted encoder and standalone jobs. The harness reconciled an empty queue before resubmitting. This added 43.4 and 39.6 seconds respectively, included in the observed totals. Never automatically repeat a submission of uncertain status. RunPod can assign a different host even on the next job. RunPod reported the model as deployed while each new worker was still initializing. These are observations from one pair per role. They do not establish how much delay came from pulling the image or how long another user will wait.

The next prepared render stayed on the replacement worker and reused the transformer. It reached playback in 162.8 s, against 158.3 s for the original warm follow-up. The smaller encoder reused Qwen after 110 s idle and returned its receipt in 10.8 s.

An additional standalone control on a newly created queue with the original image took 248.1 s, including two refusals, 14.5 s of provider delay and 190.4 s of execution. A new endpoint can use a host that already has the image. The standalone follow-ups spent 139.60 and 139.55 s sampling. Model loading and saving took longer on the worker with the smaller image.

All four encoder results in the table had the same SHA-256 and size (45,281,552 bytes). Check all 124 frames, stereo sound and the movie checksum in the retained archive. For the first movie from each arm, average absolute RGB change on 160 × 280 area reductions was 1.00/255 for prepared input and 0.94/255 for standalone. The original workers varied by 1.02 and 0.96 on their own repeats. Stereo waveform correlations at 24 kHz were 0.9953 and 0.9941 across images, compared with 0.9942 and 0.9956 on original repeats. This is a numerical check on one shot. It does not establish perceptual equivalence. The first smaller standalone worker peaked at 24.70 GiB during sampling and 3.95 GiB during video decode.

The smaller images remove unused runtime files. Keep the existing cost and time estimates until there are enough measurements across hosts to change them. Test new image revisions after idle as well, with both DeCo head layouts and a seed-only reroll from an earlier preparation.
