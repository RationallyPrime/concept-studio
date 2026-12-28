# Native H3 queue image · RTX 5090

Build on Linux amd64 from a clean ConceptStudio revision. The [handler](h3_serverless.py) runs in the render interpreter with the queue SDK on its import path. The pinned parent supplies Python 3.12, PyTorch 2.10.0+cu130, Triton 3.6.0, FFmpeg and ffprobe. Keep weights, credentials and jobs outside the build context.

For the current production images start with the [three final build targets and live screening](../images/native-h3/README.md). The original image assembly below documents their inputs.

## Inputs

Set `COMFY` to a local ComfyUI checkout and `ARTIFACTS` to an absolute directory containing the two DeCo archives and a `wheels/` directory. The archives and wheels are external release inputs. Use exactly these 23 Linux x86-64 CPython 3.12 wheels, including compatible universal and stable ABI wheels. The assembly checks the sorted list of wheel filenames and SHA-256 digests before extraction.

```text
accelerate==1.16.0 apache-tvm-ffi==0.1.16 comfy-kitchen==0.2.41
cuda-bindings==13.0.3 cuda-pathfinder==1.10.2 cuda-python==13.0.3
diffusers==0.43.0 h11==0.16.0 hf-xet==1.8.2 httpcore==1.0.9 httpx==0.28.1
huggingface-hub==1.33.0 importlib-metadata==8.7.1 nvidia-cutlass-dsl==4.9.0
nvidia-cutlass-dsl-libs-base==4.9.0 nvidia-cutlass-dsl-libs-core==4.9.0
nvidia-cutlass-dsl-libs-cu13==4.9.0 regex==2026.12.23 safetensors==0.8.0
tokenizers==0.23.3 transformers==5.22.2 typing-extensions==4.16.0 zipp==3.23.0
```

## Assemble one layer

Run in Bash at the repository root with the parent image available locally. Use a fresh context for every build. The seven-head archive supplies the shared Torch 2.10-compatible Python package.

```bash
set -euo pipefail
context=$(mktemp -d)
n="$context/opt/native"
mkdir -p "$n"/{deps,deco7,tokenizer}
(cd "$ARTIFACTS/wheels" && sha256sum *.whl | LC_ALL=C sort) > "$n/deps/wheels.sha256"
(cd "$n/deps" && echo '32437b91c9bda5977017028ee34f3ed725b80fa7b3317cee157250881c3807f7  wheels.sha256' | sha256sum -c -)
for wheel in "$ARTIFACTS"/wheels/*.whl; do
  python3.12 -m zipfile -e "$wheel" "$n/deps"
done
(cd "$ARTIFACTS" && sha256sum -c - <<'PINS'
c7e76a15bf83f37c2bc79ae3da6d5f09643450c8888e0e60d90023d6d6d158d8  deco.tgz
0032f2792d8d41311b38d50c0e07ae55ef594e273080fd03dcbaf1c79e68717e  deco7.tgz
PINS
)
tar -xzf "$ARTIFACTS/deco.tgz" -C "$n" ./README ./LICENSE ./deco_aot.py ./prep.o ./attn.o
tar -xzf "$ARTIFACTS/deco7.tgz" -C "$n/deco7"
mv "$n/deco7/deco_attention" "$n/"
for file in merges.txt vocab.json tokenizer_config.json; do
  git -C "$COMFY" show "c5751c81abe131202eea9e4c66d000589013dd0b:comfy/text_encoders/qwen25_tokenizer/$file" > "$n/tokenizer/$file"
done
cp --parents pod/scripts/render_serverless.py pod/render/h3_int8_weights.json pod/images/render/weights.txt \
  app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json \
  pod/render/{native_h3,singularity,h3_{attention,baseline,components,conditioning,int8,parity,quant,reuse,sampler,serverless,speed,workloads}}.py \
  pod/render/custom_nodes/ComfyUI-H3Forge/{h3forge/*.py,LICENSE,docs/REFPACKS-NOTICE.md} \
  pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/{canvas,shot_prompt}.py "$n/"
docker build --platform linux/amd64 --network=none -t native-h3:local -f - "$context" <<'IMAGE'
FROM ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit@sha256:980291324d9d57987491cc7233eea7a5278b900f6a6f47ce47f71264619d465d
COPY opt/native/ /opt/native/
WORKDIR /opt/native
ENV PYTHONPATH=/opt/native:/opt/native/deps:/opt/native/deps/nvidia_cutlass_dsl/dsl_packages:/opt/worker/lib/python3.12/site-packages \
    HF_HUB_OFFLINE=1 OMP_NUM_THREADS=2 CUTE_DSL_ARCH=sm_120a PYTORCH_ALLOC_CONF=expandable_segments:True \
    FLASHINFER_DISABLE_JIT=1 FLASHINFER_CUDA_ARCH_LIST=12.0a TVM_FFI_DISABLE_TORCH_C_DLPACK=1
ENTRYPOINT ["/opt/render-venv/bin/python","-m","pod.render.h3_serverless"]
CMD []
IMAGE
```

## DeCo provenance and verification

The two exports use [TensorRT-LLM v1.4.0rc8 DeCo](https://github.com/NVIDIA/TensorRT-LLM/tree/v1.4.0rc8/tensorrt_llm/_torch/visual_gen/cute_dsl_kernels/blackwell/deco_attention). Keep the top-level Python files, `common/`, `sm120/`, licence and notices. The standalone runtime removes the TensorRT logger, raises on a compile-cache miss and uses `torch.cuda.is_current_stream_capturing()` in `runtime.py` and `inputs.py`.

For replacement objects, use a Linux x86-64 CPU builder with `torch==2.10.0+cpu`, Triton 3.6.0, CUDA Python 13.0.3 and CUTLASS DSL 4.9.0 with CUDA 13. Set `CUTE_DSL_ARCH=sm_120a` before Python. Run each export kit's `python rebuild.py prep` and `python rebuild.py attn` from its extracted directory. The separate build scripts use CuTe `dump_to_object` for the 170-SM layout, batch 1, 76,251 rows, 128 channels and either 56 heads or seven. Shared rank (32, 32), NVFP4 QK and PV, threshold 4.0, no smoothing. The `attn.o` bytes match across kits. Keep the distinct `prep.o` and `deco_aot.py` pairs. Keep the two `rebuild.py` files alongside the archives. Neither the archives nor Git include these build scripts.

| Export | SHA-256 of the matching build script |
| --- | --- |
| 56 heads | `a8cccf2921c52d0129c72be7dfc42ad73ecddc66eba6c4b4d46650494b2af526` |
| 7 heads | `7d6d8aa9288803765b0b5bd5dd4f40f213f3b0cba5ec5d34bb4aa52281ed00e0` |

Run `python -m pytest -q pod/render/tests/test_h3_serverless.py` in the [CPU test environment](NATIVE-H3-INT8.md#reproduce-offline). The tests use substitute kernels. A rebuilt export needs a separate 5090 check of both head layouts. Provision the exact repository, revision and inventory digest from `snapshot(role)` in [the handler](h3_serverless.py). Verify the required [weight pins](h3_int8_weights.json) for that role at provisioning. The worker checks inventory, sizes and available blob addresses before loading.

The 25 December 2026 OCI build recorded manifest `sha256:57ce28abdcfcf9f437634e8e98f0669e7bc1fefe03f745c4f3b777c11467f50b`. It appended a normalized PAX layer with gzip level 3 and zero timestamps. Docker can produce a different manifest for the same files. Record the actual image digest with the source revision, model revision and inventory digest for every release.

The first routing candidate applies a source-only layer over that first worker. It includes the shared ClipLoops prompt helper, pinned speed recipe and adapter manifest. Its public manifest digest is `sha256:0a250a80e1e81d415d1723c19bee5fb4544ccd7850cae06ec00b834a66180b03`. The standard role needs no extra variables. The [two-worker route](NATIVE-H3-INT8.md#comparing-one-worker-with-two) uses separate templates with `H3_ROLE=encoder` and `H3_ROLE=renderer`. Neither worker needs a general Hub write token. The optional Pika adapter is fetched and verified on the GPU host only when requested.

For the optional direct handoff, the encoder image `ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-ref2va-a2c869f60089@sha256:7ada9f58a33efde5766b842ffb0bdfbd0c2c58b9ca2ad42d1bf7a4e7c756e6b4` adds receipt-only Xet upload. The combined production worker and split renderer used the preceding manifest in this screening. These images have the same model pins.

### Studio sequence worker

The public image for each role is pinned in [ServerlessRenderRoute.swift](../../app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift). Its source overlay updates the cache binding and lets an ordinary render return a private preparation receipt alongside the movie. The [preparation key](../../app/Sources/ConceptStudio/Compute/NativeH3Cache.swift) preserves the original standalone identifier across packaging changes. Change the conditioning version if the computation changes. The private template sets the role. Keep the short upload ticket in the request alone. Run the offline round trip and combined upload failure tests with `python -m pytest -q pod/render/tests/test_h3_split.py`.

### Separate model caches

Studio uses a separate `-lean` queue for each native role. Keep the private template and the role’s pinned model reference together. The split templates set `H3_ROLE` to `encoder` and `renderer`. Studio can recover earlier jobs through their saved account and role, including the earlier `-v2` split queues. New jobs use the screened images. A model inventory mismatch fails before sampling.

RunPod counts maximum workers across the account, even at zero minimum. If the account is full, first confirm older queues have no pending or running jobs. Set an unused queue’s maximum to zero in RunPod to free a slot. Keep its template and endpoint for outstanding receipts. Studio can wake a parked queue when a slot is available. Running older and newer clients together can require extra slots.

| Worker role | Pinned snapshot | Weight files | Bytes |
| --- | --- | --- | ---: |
| Combined | [Full](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-int8/tree/7d5c0838587ae55d44e61c91244103015f81550e) | All four | 40,427,703,523 |
| Encoder | [Qwen](https://huggingface.co/RationallyPrime/h3-native-qwen-encoder-nvfp4/tree/af6abeda1bd54b2711925ac7585406d89c3965f1) | Text and vision encoder | 15,683,129,587 |
| Renderer | [Singularity V2 and decoders](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-renderer-int8/tree/d877fbd39f3897c3f05aa0f573a7913358cc2ce6) | Transformer, video VAE and audio VAE | 24,744,573,936 |

The renderer keeps the H3 licence gate. The encoder repository distributes only the Apache-licensed Qwen file. Both worker roles still need the private read secret for user files. The tokenizer lives in the image. Keep the common logical model revision in the conditioning binding so a renderer accepts the matching encoder output. The separate `stats.native.cache_revision` identifies the physical snapshot.

For a live comparison, record request time, host assignment, model availability, first worker log, handler start, model loading, sampling and playable delivery. Leave unobserved intervals unassigned. Compare a new host, immediate repeat and after-idle repeat on matched inputs, including a changed-seed reroll. For sequences, count both workers. A smaller inventory alone cannot establish a faster first render.

### 27 December · live split queues

[Studio and worker changes](https://github.com/RationallyPrime/concept-studio/pull/414) were verified against the same 640 × 1120, 124-frame, six-picture workload as the earlier split test. Both used 30 steps. Each took one encoder job and a private handoff before the first movie. The earlier observations are historical and the worker assignments varied.

| Phase | Original full cache | Per-role caches |
| --- | ---: | ---: |
| First encoder queue delay | 357.90 s | 406.45 s |
| First encoder execution | 37.23 s | 30.63 s |
| Preparation through verification plus handoff | 422.27 s | 472.85 s |
| First renderer dispatch to playable | 183.86 s | 181.22 s |
| Immediate renderer repeat | 157.04 s | 156.76 s |
| Renderer after idle | unmeasured | 187.93 s |

The prior reported end-to-end time also included client work around these phases. The new first preparation had an earlier HTTP 409 during allocation, outside the accepted request’s clock. Check for a job ID before retrying. Both physical model mounts were ready while the runtime was still unpacking its 3.76 GB Python layer. A queue delay alone cannot distinguish host assignment, deployment and model loading.

The two new encoder results were byte-identical. The repeat spent 2.30 s in queue and 5.54 s executing. The renderer reused the transformer on the immediate repeat and reloaded it in 9.59 s after idle. Peak usage was 19.02 GiB for preparation and up to 24.55 GiB for rendering. Compared with the previous first render, mean absolute RGB difference averaged 1.00 at 160 × 280 over all frames and audio correlation was 0.9955. Earlier repeat values were 1.02 and 0.9957. These are repeatability checks. Human preference remains unscored.

Separately, Studio’s native dispatch code prepared two 124-frame shots, collected both and rerolled the first from its saved conditioning digest. The second preparation finished 133.51 s before the first movie arrived. All three movie hashes matched the take receipts. Each fully decoded with stereo sound. The live test used isolated preferences and a temporary private dataset, entering at `StudioSession.renderNative`. It exercised no interactive controls.
