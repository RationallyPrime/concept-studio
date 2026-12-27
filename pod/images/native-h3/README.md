# Native H3 runtime size

The three [build targets](Dockerfile) repackage the screened Linux amd64 workers without downloading models. The app still uses the original [route pins](../../../app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift). The proposed workers share the system and Python layers. Changing the final role does not rebuild those files.

## What ships today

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
docker buildx build --platform linux/amd64 --target encoder --progress plain --load -t native-h3:encoder .
```

Each build [checks](check.py) the role’s files, imports the packaged handler and SDK, verifies the tokenizer and exercises FFmpeg and ffprobe with networking disabled. The input images remain necessary on the build host. A clean final stage keeps removed files out of the deployment.

Before replacing the app pins, compare each candidate against its original on the intended GPU. Keep the approved request, weights, reference tokens, steps and seed fixed. Check prepared conditioning, a seed-only reroll, both DeCo head layouts, Sol, decoded video and sound, and memory headroom. Measure a fresh host, a repeat and a return after idle. Record host assignment, cache availability, extraction, handler startup and time to playable separately. Image bytes alone cannot predict queue delay, GPU memory or render speed.
