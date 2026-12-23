# Render a single H3 take without ComfyUI

The [runner](native_h3.py) reads a saved cockpit API graph and local files. It never starts a server, contacts a worker, downloads weights or changes a film. This is a separate base comparison. Studio still uses its existing renderer.

## What carries across

Use one Generate take, one beat, a custom canvas on the 32-pixel grid and 124–362 aligned frames. Supply the compiled reference sections and the shot description, soundscape and music. The runner applies the Ref2VA description heading, retains dialogue and music verbatim and takes the seed and CRF from Run. It reads image and audio entries from compiled v1 `.references.safetensors` sets using [Studio's reader](custom_nodes/ComfyUI-H3Forge/h3forge/refpack_set.py). Plain picture sockets follow the saved pictures.

The [solver](h3_sampler.py) uses 30 ER SDE steps on the SGM uniform schedule. Video and stereo audio share one transformer forward per step, with flow shifts of 12 and 3. It prepares the position grid, timestep assignments and noisy picture anchors once. It reuses stored latents and only encodes plain picture sockets. Qwen runs through layer 51 to retain the pre-normalization hidden state at index 50. Later layers and the language model head stay off the GPU. The conditioner and denoiser occupy the device in separate phases.

**The native comparison deliberately changes the model stack.** Passing `--native-base` selects local [MiniMax H3 Diffusers components](https://huggingface.co/MiniMaxAI/MiniMax-H3/tree/main) with BF16 Qwen and Ref2VA, dense attention, FP16 video VAE with its FP32 layers, and FP32 audio VAE. It omits Forge NAG, FETA, Sol, preview and VRAM patches, and all separate Enhance actions. The receipt records the source choices. It cannot load a pruned Singularity checkpoint or the cockpit's quantized weights. It rejects multi-beat takes, motion packs, anchors, LoRAs, negative prompts and other sampling recipes. This comparison cannot establish a speedup at equal quality.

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

On an authorized CUDA device, point `WEIGHTS` at a local snapshot containing `text_encoder/`, `tokenizer/`, `processor/`, `transformer_ref/`, `vae/` and `audio_vae/`. Set `OUTPUT` to a new directory. The runner refuses an existing directory.

```sh
python -m pod.render.native_h3 "$JOB" --sets "$SETS" --pictures "$PICTURES" \
  --native-base "$WEIGHTS" --output "$OUTPUT"
```

It saves `shot_0001.safetensors` before decoding. The normalized tensors are `video` [1,24,T,H/16,W/16] and `audio` [1,32,2,A]. Successful delivery adds `shot_0001.mp4` at 24 fps with 32 kHz stereo, `shot_0001_last.png` and `manifest.json` with the prompt, source choices, effective comparison and phase timings in seconds. These files are for standalone evaluation. Studio import, full checkpoint memory fit, measured throughput and blind A/V review are still open. See the [benchmark criteria](../../app/docs/BLACKWELL-RUNTIME.md).
