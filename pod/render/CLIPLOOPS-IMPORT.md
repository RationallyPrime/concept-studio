# ClipLoops import and public-source screening

The source is `environments/custom_nodes/ComfyUI-MMH3-ClipLoops` from the private
`RationallyPrime/prime-studios` production repository, commit
`c6cdc53f78afa4df94ad7139b3df8558f23639c6`. The import used a Git archive
of that commit, including the selected files from `tests/`. No separate
ClipLoops LICENSE or NOTICE was present at that revision. ADR-0006 records
the owner's decision to move the code here.

## Source commit compared with the running kit

A recursive byte comparison of all 25 ClipLoops files in the commit with the
pack in the extracted `kit/archives/h3-cockpit-nodes-20261203c.tar.gz`
found identical paths and 24 byte-identical files. The boot script specifies
archive SHA-256 `174c024972e1c89ec07907aa54f216caff3322a51c1191dd0a3313a9f0b6a178`.

The only differing file is `runs.py`. Its SHA-256 is
`b5d9a43cb41fefbd12c9f39cf31669aa67d5685a4368190c0ad1b45b10b2c535`
in the overlay and `9f17575ac46fc48a686c9413d56a94219e9129b1e0feb22538e9d62a3d69b28f`
in the source commit. In the overlay, `run_base` requires a studio shot name
to begin with uppercase letters, at least two digits and a hyphen, followed
by a nonempty suffix without spaces or path separators. Its validation error
gives a production-specific example. The source checks the shot alongside
the project, scene and run name as a single folder component. A complete set
of folder names is still required. An empty component, a separator, `.` or
`..` is rejected. The import keeps the source behavior. For example, a studio
shot called `shot-42` is accepted. Scratch paths, filenames and the actual
sampling and frozen hand-over code were identical in the compared copies.

## Public pack compared with the overlay

All sixteen Python modules remain under their original names. All sixteen
differ in bytes after formatting and import sorting. The table accounts for
the changes beyond formatting, including the source difference above.

| File | Public import |
| --- | --- |
| `__init__.py` | Registers the 15 MMH3 classes in the fixed graph. Removes the unused classes listed below, their options base and their imports. Replaces studio-specific tooltips. Types the mixed shot and plan dictionaries, makes existing reference guards explicit and preserves truncating zip behavior. |
| `assemble.py` | Uses iterable unpacking for command argument lists and narrows the optional settings dictionary before using it. |
| `canvas.py` | Uses ASCII dimensions in a docstring. |
| `cockpit.py` | Removes the unused anchor-strip and suffix classes. Preserves exception causes, annotates mixed preset values and expresses adjacent-pair iteration directly. |
| `frames.py` | Preserves the file descriptor lifetime of the streaming encoder. Its pipe is checked before writing. Too few frames to open an encoder produce an explicit error. |
| `frozen.py` | Removes a redundant integer cast after rounding. Retains the frozen hand-over threshold and sampling stages. |
| `gpt_image.py` | Reads the API key from `OPENAI_API_KEY`. Removes the home-directory key-file fallback. After import (review of PR #137): a requeue of a request that is still running after Cancel joins that request instead of sending a second paid one. |
| `models.py` | Ruff formatting and import sorting. |
| `openrouter.py` | Reads the API key from `OPENROUTER_API_KEY`. Removes the home-directory and key-file lookup and updates the missing-key message. |
| `references.py` | Replaces private cast labels and set examples, preserves zip behavior and binds the active section name in its text replacement. |
| `runs.py` | Uses the recorded source's single-component shot validation above. Removes the private studio name from the docstring. |
| `slate.py` | Removes a redundant integer cast, preserves zip behavior and uses ASCII dimensions in a docstring. |
| `takes.py` | Uses explicit zip and adjacent-pair semantics. Checks the dynamically discovered guidance module before accessing its settings. |
| `telemetry.py` | Ruff formatting and import sorting. The existing Logfire integration uses the pod owner's environment. |
| `vllm_server.py` | Removes a personal credit from a tuning comment and uses `contextlib.suppress` for the existing process-cleanup exceptions. |
| `writer.py` | Replaces private cast/set examples, including the example the model sees when a RefPack is selected. Removes personal credits and obsolete key-file instructions. Uses Pillow's named Lanczos resampling enum, checks that the Hub returned file metadata, and types the mixed fallback state. |
| Cockpit controls | ConceptStudio submits the fixed graph directly. The browser extension (`web/mmh3_cockpit.js`, copied unchanged from prime-studios main) and the `/mmh3/run`, `/mmh3/llm_models` and `/mmh3/speed_presets` routes were removed at import and restored on 2026-12-21 by owner decision (ADR-0006 follow-up), so a kit pod can open the cockpit graph in ComfyUI. The app never loads them. |
| `skills/h3-prompt-writing/SKILL.md.draft-20261110` | Excluded. The writer reads the active prompt materials only. |
| `ty.toml` | Added to describe the image-only imports for CPU type checking. |

The remaining seven files are byte-identical to the overlay. They are
`skills/h3-prompt-writing/{SKILL.md,references/base-en.txt,references/ref-en.txt,references/pipe-timeline-en.txt}`
and `skills/h3-image-prompt-writing/{SKILL.md,references/t2i-en.txt,references/edit-en.txt}`.
The writer opens these files at run time.

## Scope and screening

- The excluded classes are `MMH3SamplingOptions`, `MMH3GenerationOptions`,
  `MMH3RefinementOptions`, `MMH3TiledVAE`, `MMH3TextOffload`,
  `MMH3AllocatorCleanup`, `MMH3UpscaleOptions`, `MMH3InterpolationOptions`,
  `MMH3GenerateReferenceTakes`, `MMH3SaveReferenceTakeOne`,
  `MMH3EnhanceReferenceTakes`, `MMH3EnhanceReferenceTakeOne`,
  `MMH3OneMoreTrySeamAB`, `MMH3EnhancementSuffix` and `MMH3AnchorStrip`.
  The app's fixed graph never requests them. Metadata readers still recognize
  older names when inspecting a saved take.
- Only the pack and seven test files were selected. Production assets, private
  workflows, LoRAs, shot prompts and identities, `pipeline/canon`,
  the kit, other node packs and repository tooling were excluded. The original
  project-specific scene, character, set and adapter examples in Python and
  tests have neutral replacements. The sibling NVIDIA pack in the overlay
  supplies optional RTX effects and is outside this first-party import.
- The import contains no keys, tokens, credential files or personal absolute
  paths. Secret-name placeholders are environment-variable references. Standard
  system font locations and pod-relative infrastructure paths remain. Hosted
  writer and image requests require the user's own provider credentials.
- The default local writer checkpoint is
  `RationallyPrime/Lilith-31B-v1.0-NVFP4A16`. The source describes this
  quantization as the owner's build. The writer requests it from the Hub.
  On 2026-12-07 its unauthenticated Hub model-info endpoint returned HTTP
  401. Access to that exact optional checkpoint requires verification using
  an authorized account. Hosted-writer failures can select the local model. Source for the optional
  shared, multi-GPU agent-model server launcher `/workspace/agent/enhancer.sh`
  lives in the private kit. Ordinary clip and long-take sampling does not call
  that launcher. Runtime-selected RefPack loaders and RTX effect nodes
  are individual integrations, distinct from the graph's literal node types.
- The three `test_cockpit_*` files, both hand-over files, the writer-skill test
  imported by the reference tests, and the studio run-path test come from the
  same commit. Fixture names and pack paths were adapted. The run-path test's
  two obsolete expectations of a studio-specific shot ID now exercise unsafe
  components, with a positive test for a general shot ID. The writer source
  assertion normalizes Python formatting before inspecting its wiring.
- Ruff uses the repository rules. A single `SIM115` exception documents the
  encoder's temporary stderr file, which must span calls to write and close.
  The pack type-checks with a temporary importable package name because the
  loader uses a hyphenated directory. Only explicitly named runtime imports
  absent from the CPU environment are allowed unresolved.
