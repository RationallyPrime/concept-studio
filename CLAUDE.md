# concept-studio — notes for coding sessions

Follow the [same-PR roadmap rule](AGENTS.md) when writing and reviewing changes.

Public repo. Swift `ConceptCore` (`app/Sources/ConceptCore/`) is the single implementation of
the captioning pipeline; the original root Python captioner (`src/concept_captioner/`) was retired
after commit `0a39d662` (see [docs/ADR-LOG.md](docs/ADR-LOG.md) ADR-0008).

## What this is, in the owner's words

A captioning pipeline for diffusion LoRA training sets where four things are injected, never
hard-wired:

1. **The language model.** Gemini, Claude, GPT, OpenRouter-hosted models, or local inference,
   as the brain behind the captions.
2. **The caption-writing instructions.** An Agent Skill (`SKILL.md` per the Agent Skills
   specification), supplied by the user. `ConceptCore` bundles the canonical default at
   `app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/` (example skill in
   `app/Examples/skill-example/`).
3. **The data source.** Images or video clips from a local folder or a Hugging Face dataset.
4. **The output destination.** Captions to local sidecars (`SidecarSink`), or back into a Hugging
   Face dataset (`HubFolderSink`, defaulted to private; from Terminal with
   `ConceptStudio caption`, not yet in the app UI).

The *shape* of the caption (MiniMax H3 fields, FLUX prose, LTX prose, plain prose, or a user's
own) changes to fit the model being trained; that is the **profile**, a Markdown file in the
skill. An optional **critic** (a second model, on only when the job names a `critic` endpoint)
can reject a caption once with notes. The one mechanical check is that every mapped trigger
appears in the caption and no unmapped trigger does.
Stakes are low: captions get iterated on by running the tool again. Keep the pipeline simple.

## Who decides what

Product direction and design decisions belong to the owner. A session that believes a
requirement, invariant or layout should change writes the proposal down (in the plan or the PR
description) and stops there. It does not implement the change, rename the requirement, or
record its own preference as the project's intent. Routine engineering judgment inside the
stated design is the session's to make.

## Decisions already taken (do not reopen without the owner)

The app's owner decisions are preserved verbatim in [docs/ADR-LOG.md](docs/ADR-LOG.md). Read them
before changing the app or its contracts. Implementation does not retire a decision; retain it and
record any owner-approved supersession explicitly.

- **Swift `ConceptCore` is the single captioning implementation** (ADR-0008, 2026-12-14). The job
  file (`app/Examples/job.example.yaml`), skill directory (`SKILL.md`, named references,
  `references/profiles/*.md`) and response record are its contract. The Python CLI was retired at
  `0a39d662`. Its commands (`run`, `hf`, `show-prompt`, `validate`) and Hub caption write-back
  returned natively as `ConceptStudio caption` (#324); see [docs/CLI.md](docs/CLI.md).
- **Local inference is a vLLM server**, addressed as `vllm:<model>` with a `base_url`. There
  is no in-process transformers path.
- **Instructions follow the Agent Skills spec** and are loaded **eagerly** into the model's
  instructions.
- **Sources and sinks are ConceptCore's own protocols** (`ImageSource`, `CaptionSink`).

## Deliberately not in this project (owner's decisions, 2026-10-10)

v0.1 carried machinery the owner has since cut. Do not reintroduce any of it.

- No served-model-vs-requested-model check. The served name may sit in a log; it fails nothing.
- No hash binding, no resume integrity. A caption that already exists is skipped unless
  overwritten; a record with `source: human` is never overwritten. One plain JSON
  response record per captioned image is kept because the owner wants it, not as an audit trail.
- No regex or format checks on caption text. The single exception is the exact-token trigger
  check. The model is trusted to follow the profile; if it does not, the fix is to rerun.
- No claim-ledger critic schema. The critic is `approved` plus `notes`, and it is optional.
- No "no real concept names" rule. Triggers are runtime inputs; example data is synthetic
  because there is nothing else it could be.

## Tooling

- Tool versions (uv, ruff, ty, swiftlint, swiftformat, bun) come from `mise.toml`: `mise install`.
- Swift app and core live in `app/` (`ConceptCore`, `ShotsMedia`, `PrevisCore`, `ConceptStudio`,
  `shots-export`).
- Python pod packages live in `pod/agent`, `pod/podctl`, and `pod/trace` (each with its own
  `pyproject.toml` and `uv.lock`). `pod/scripts` and `pod/render` share Ruff configuration from
  the root `pyproject.toml`.
- Cross-language test fixtures live in `tests/fixtures/` (such as `local-input-digest.json`).
