# ComfyUI-H3Forge

Imported from RationallyPrime/ComfyUI-H3Forge, commit
`3179e04db82924b527e4e2cbc836c63825a3f0c7`. The original contributors
retain their Apache-2.0 attribution. The full license accompanies this pack.
ConceptStudio now maintains the imported nodes. The upstream project describes
its design lineage below. [Source at import](https://github.com/RationallyPrime/ComfyUI-H3Forge/tree/3179e04db82924b527e4e2cbc836c63825a3f0c7)

## A still from a saved RefPack scene

Place the existing `*.references.safetensors` scene under `models/refpacks/references/`.
In **H3 Forge — RefPack Image Conditioning**, select it and connect the MiniMax H3
Qwen3-VL text encoder. Use an H3 Image checkpoint for sampling and its matching
image VAE for decoding. The node returns positive conditioning, a blank image
latent at the requested size and the reference map. The scene already carries
the vision pixels and reference latents.

For a person in pictures 1–3, a coat in 4–5 and a room in 6, try
`<Character 1> wears the outfit in <Outfit 1> beside the window at <Location 1>.`
The image prompt keeps the subject definitions and puts the resolved instruction
in `description`. Leave raw mode off to expand the labels. Use raw mode only
with a complete image prompt whose picture numbers already match the map.

A still originally encoded for Ref2VA works here. A clip or audio entry requires
a stills-only selection or a video take. Before submitting a job, a Python caller
can run `refpack_set.check_image_set(path)` on the saved header without a model.
The CPU example is in [test_refpack_image.py](tests/test_refpack_image.py).

## Design lineage and nearby work

H3Forge is an original implementation informed by native ComfyUI's MiniMax-H3 packed layout and wrapper seams, [ComfyUI's context-window pyramid and ordered-halving sequence](https://github.com/Comfy-Org/ComfyUI/blob/master/comfy/context_windows.py), WanVideoWrapper's context scheduling, and Enhance-A-Video/FETA's off-diagonal temporal-attention gain. The H3 ecosystem now has several useful neighboring projects:

- [ComfyUI-SolAttn-H3](https://github.com/quzopl/ComfyUI-SolAttn-H3) demonstrates disciplined sparse-attention integration, named fallback reasons, self-tests, and per-run telemetry. H3Forge keeps its own H3-aware sparse topology and now applies the same principle of reporting the actual context plan it ran.
- [ComfyUI-YCNodes-MiniMax-H3](https://github.com/yichengup/ComfyUI-YCNodes-MiniMax-H3) introduced a practical global/local Prompt Relay UI with explicit segment lengths. [T8's MiniMax H3 nodes](https://github.com/T8mars/comfyui-minimax-h3-audio-T8) go further with validated frame/second/percent ranges and absolute-timeline projection across sequential long-video segments. H3Forge independently adopts the small composable part that fits its different mechanism: a repeated global anchor and exact unequal relative spans for independently encoded context-window prompts.
- [ComfyUI-MMH3Tools](https://github.com/ckinpdx/ComfyUI-MMH3Tools) and [ComfyUI-H3-Toolkit](https://github.com/wordbrew/ComfyUI-H3-Toolkit) are stronger at H3 frame/audio-grid utilities, workflow validation, and staged long-video mechanics. H3Forge continues to use its own synchronized per-denoise A/V windows with transplanted absolute positions rather than importing a sequential continuation engine.
- [ComfyUI-MiniMax-H3-LongMedia](https://github.com/vizart-vj/ComfyUI-MiniMax-H3-LongMedia) is a fuller end-user long-media system with sequential execution, continuation overlap, streaming/offload, and a memory governor. H3Forge remains the smaller inference-surgery layer and composes with KJNodes' feed-forward chunker instead of duplicating that application shell.
- [H3-Optimizations](https://github.com/Zironic/H3-Optimizations) provides unusually thorough GPU diagnostics and benchmark harnesses. H3Forge's retained artifact and Blackwell matrix serve the same evidence goal, but its benchmark coverage is still less mature.

These are design comparisons, not copied source. In particular, T8 is GPL-3.0-or-later while H3Forge is Apache-2.0; H3Forge's duration routing and reporting here were implemented independently against its existing data path.

No upstream model weights are included.

## License

Apache-2.0. See `LICENSE`.
