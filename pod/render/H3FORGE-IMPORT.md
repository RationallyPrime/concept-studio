# H3Forge source and screening

The pack under `custom_nodes/ComfyUI-H3Forge` comes from
`RationallyPrime/ComfyUI-H3Forge` at
`3179e04db82924b527e4e2cbc836c63825a3f0c7`, exported with
`git archive`. The kit boot script installs this revision over the
image snapshot's older `23035a4`. The current pack keeps the original
module layout, version file, Apache-2.0 license and design credits. The app uses
the combined Guidance node for FETA and NAG, the Chained A/V Context Windows
node for long takes, and the native RefPack compiler. The renderer no longer
registers standalone guidance, timeline planning or separate asset routing nodes.
[Upstream tree](https://github.com/RationallyPrime/ComfyUI-H3Forge/tree/3179e04db82924b527e4e2cbc836c63825a3f0c7)

For moving repairs, the imported window node accepts an optional
`mask_sha256`. With this input the decoded masks must match the approved
8-bit frames, in order and at the source dimensions. The app checks that
the worker supports this input before sending the repair. Ordinary
rectangles and unmasked repairs keep the existing node behaviour.

## Public import

- Retained the CPU behavior tests, shared helpers and masked-interval API workflow
  exercised by the renoise test. The example identifies models and input media by filename.
- Replaced project-specific character and location names with neutral examples.
- Left out the upstream release and merge automation (including its own
  announcement test), package lock and CI, generated file list, project
  examples, UI workflow, render reports, quality measurements and operational
  instructions. Those files belong to the original project or its testing
  environment. Screening covered credentials and personal machine paths in
  the selected files. The import contains no weights or private media.
- The Python files follow the repository's Ruff rules. Lint changes include
  explicit non-strict zips, adjacent pairs, normalized imports and formatting.
  One existing, line-specific `F401` exception in `attention.py` checks that
  both PyTorch FlexAttention entry points can be imported.
  Type annotations and presence checks describe the values passed by ComfyUI.
  The type checker uses the agent environment and permits only the ComfyUI
  imports supplied at runtime. The pack entry point has a line-specific
  exception for the relative import that ComfyUI resolves after naming the
  package from its on-disk directory.

## CPU test scope

The original core-contract tests extract the relevant method definitions from
ComfyUI commit `250b2e9551a7bc7a8ebb5beb07e0fecd2983e04a` and exercise them
with CPU tensors. Set `H3FORGE_COMFY_SOURCE` to that checkout and run
`python -m pytest tests` from the pack directory using the agent venv with
PyTorch 2.8 installed. This fixture matches H3Forge's own CI. The render
image has its own ComfyUI pin. CI stages the two public RefPacks at the
commits in `pod/images/render/packs.txt` as siblings to exercise the actual
safetensors round-trip. Three cases require CUDA BF16, compiled FlexAttention
or native Sol and skip on a CPU runner.
