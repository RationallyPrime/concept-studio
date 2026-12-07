# H3Forge source and screening

The pack under `custom_nodes/ComfyUI-H3Forge` comes from
`RationallyPrime/ComfyUI-H3Forge` at
`3179e04db82924b527e4e2cbc836c63825a3f0c7`, exported with
`git archive`. The kit boot script installs this revision over the
image snapshot's older `23035a4`. The copied pack retains the original
module layout, ComfyUI registration names, version file, Apache-2.0 license
and the upstream README's design credits. The 13 registered classes
include the window and hand-over implementation, `H3ForgeRenoiseWindow`
and `H3ForgeRenoiseStitch`. [Upstream tree](https://github.com/RationallyPrime/ComfyUI-H3Forge/tree/3179e04db82924b527e4e2cbc836c63825a3f0c7)

## Public import

- Kept every runtime Python module, both test helpers, all node and behavior
  tests, and the small masked-interval API workflow exercised by the renoise
  test. The example identifies models and input media by filename.
- Replaced project character, costume, location and motion names with neutral
  examples in the beat reference tooltip, its docstring, and the tests for
  beat references, RefX and RefPacks. This includes input strings and their
  expected outputs. A comparison of `INPUT_TYPES()` for all 13 registered
  classes found identical input groups, names, types, defaults, choices
  and bounds. One tooltip uses the new example names.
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

A redacted Gitleaks scan flagged `BEAT_REFS_KEY` in `h3forge/beat_refs.py`.
The value is the dictionary field name `h3forge_beat_refmods` used to pass
conditioning between nodes. The source and the import use the same field name.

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
