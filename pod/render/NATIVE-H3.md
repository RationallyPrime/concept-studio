# Render a single H3 take without ComfyUI

The [runner](native_h3.py) reads a saved cockpit API graph and local files. It never starts a server, contacts a worker, downloads weights or changes a film. This is a separate inference command. Studio still uses its existing renderer.

For the separate four-file INT8 ConvRot worker, archived empty-reference jobs and Comfy parity commands, use [Compare the native H3 INT8 worker](NATIVE-H3-INT8.md). The options below apply to the original BF16 and Diffusers command.

## What carries across

Use one Generate take, one beat, a custom canvas on the 32-pixel grid and 124–362 aligned frames. Supply the compiled reference sections and the shot description, soundscape and music. The runner applies the Ref2VA description heading, retains dialogue and music verbatim and takes the seed and CRF from Run. It reads image and audio entries from compiled v1 `.references.safetensors` sets using [Studio's reader](custom_nodes/ComfyUI-H3Forge/h3forge/refpack_set.py). The first occurrence of each set determines its order. Frozen beat selections keep shared references, companions and original picture and audio numbers through Qwen tokenization. Plain picture sockets follow the saved pictures and stay shared. All picture anchors receive seeded noise on CPU before transfer to the denoiser.

The [solver](h3_sampler.py) uses 30 ER SDE steps on the SGM uniform schedule. Video and stereo audio share one transformer forward per step, with flow shifts of 12 and 3. It prepares the position grid, timestep assignments and noisy picture anchors once. It reuses stored latents and only encodes plain picture sockets. Qwen runs through layer 51 to retain the pre-normalization hidden state at index 50. Later layers and the language model head stay off the GPU. The conditioner and denoiser occupy the device in separate phases.

## Choose the denoiser explicitly

- **Singularity BF16** uses [the pruned v2 checkpoint](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/ad00372f4245477913c9ef8ca020a083d2e9fa17) named in the source graph. The [native transformer](singularity.py) checks all 532 keys, shapes and dtypes before allocating the model. It retains fused QKV, interpolates the FP32 time curve, promotes the small FP16 AdaLN projections to FP32 and computes output heads only on generated rows. Refined text, projected references, rotary tables, timestep basis and FETA indices live for one take. It honors full-schedule FETA settings and applies Forge NAG-lite only when negative text is present. A beat's own negative takes precedence over the shared negative.
- **Diffusers base** selects the unpruned Ref2VA transformer from a local [MiniMax H3 snapshot](https://huggingface.co/MiniMaxAI/MiniMax-H3/tree/main) and omits Forge guidance. Negative text is rejected on this path.

Both use the snapshot's BF16 Qwen, FP16 video VAE with FP32 layers, and FP32 audio VAE. Both omit preview, VRAM patches and separate Enhance actions. Multi-beat takes, motion packs, anchors, LoRAs, quantized weights and other sampling recipes are unsupported. CUDA denoising uses dense fused scaled dot product attention. The default `--attention auto` allows PyTorch to select Flash, cuDNN or memory-efficient attention. Pin one with `--attention flash`, `cudnn` or `efficient`. Unsupported selections fail. This replaces Sol sparse attention and any custom dense kernels in the original worker, so the comparison cannot establish a speedup at equal quality.

## Run from the repository root

Use Python 3.12 with PyTorch and matching torchvision for the device, plus FFmpeg with libx264 and AAC and ffprobe. In a dedicated environment with those prerequisites, install the tested Python components. The CPU test used PyTorch 2.15.0 and torchvision 0.29.2.

```sh
uv pip install diffusers==0.43.0 transformers==5.22.2 accelerate==1.16.0 safetensors pillow numpy pytest
OMP_NUM_THREADS=2 python -m pytest -q pod/render/tests/test_native_h3.py
```

Set `JOB` to the saved API graph JSON, `SETS` to the folder of compiled sets and `PICTURES` to the folder of plain input images. Omit `--pictures` for a job with only compiled references. The offline check reads the tensors and prints the full private prompt and comparison settings. It loads no model weights.

```sh
python -m pod.render.native_h3 "$JOB" --sets "$SETS" --pictures "$PICTURES" --check
```

Set `CHECKPOINT` to the local Singularity BF16 safetensors file. The following check also validates its header without reading the model tensors. It checks the source filename and layout. Weight provenance and payload integrity still depend on the staged copy.

```sh
python -m pod.render.native_h3 "$JOB" --sets "$SETS" --pictures "$PICTURES" \
  --singularity "$CHECKPOINT" --check
```

On an authorized CUDA device, point `WEIGHTS` at a local snapshot containing `text_encoder/`, `tokenizer/`, `processor/`, `vae/` and `audio_vae/`. Set `OUTPUT` to a new directory. The runner refuses an existing directory.

```sh
python -m pod.render.native_h3 "$JOB" --sets "$SETS" --pictures "$PICTURES" \
  --singularity "$CHECKPOINT" --components "$WEIGHTS" --output "$OUTPUT"
```

For the Diffusers comparison, replace `--singularity "$CHECKPOINT" --components "$WEIGHTS"` with `--native-base "$WEIGHTS"`. That snapshot must also contain `transformer_ref/`. Use a new output folder for each run.

It saves `shot_0001.safetensors` before decoding. The normalized tensors are `video` [1,24,T,H/16,W/16] and `audio` [1,32,2,A]. Successful delivery adds `shot_0001.mp4` at 24 fps with 32 kHz stereo, `shot_0001_last.png` and `manifest.json` with the prompt, source choices, effective comparison and phase timings in seconds. These files are for standalone evaluation. Studio import, full checkpoint memory fit, measured throughput and blind A/V review are still open. See the [benchmark criteria](../../app/docs/BLACKWELL-RUNTIME.md).
