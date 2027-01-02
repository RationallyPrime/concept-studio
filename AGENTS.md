# ConceptStudio

ConceptStudio is a native macOS app for directing a generative film and for teaching a diffusion model one concept. A filmmaker rehearses a shot, renders takes, chooses one and cuts a scene. The same app can caption a folder of pictures or clips and train a LoRA on a rented GPU. The public installer can lag `main`. The [user manual](app/docs/manual/Manual.md) is the description of what a person can do. [ROADMAP.md](ROADMAP.md) separates merged source, a live screening and a public release.

## Where the code lives

| Area | Path |
| --- | --- |
| Mac app | `app/Sources/ConceptStudio/` |
| Captioning pipeline | `app/Sources/ConceptCore/` |
| Shot media, prompts and reference accounting | `app/Sources/ShotsMedia/` |
| Blockout geometry | `app/PrevisCore/` |
| Headless shot export | `app/Sources/ShotsExportTool/` (`shots-export`) |
| GPU images, workers and the pod agent | `pod/` |

## Code and test map

- Changing a take affects every placement of the shot. Each trim is independent. Follow `TakeReviewChoice` and `TakeChoiceModifier`. Run `TakeReviewChoiceTests` and `CityLightsManualChecksTests` for trim movement and persistence.
- For a seed-only reroll, trace `ServerlessRenderSheet` → `ProductionProject.nativeReroll` → `StudioSession+NativeH3`. Test `restoredTakeRerollReusesPreparedInput`. Check receipts and collection separately in `ServerlessCollectionTests`.
- Preserve World versions, per-film recordings and links. Check `ProductionWorldTests`, `VoiceCastingTests` and `ScreenplayLinkTests` when changing identity or script data.
- `ProductionCommand` owns CLI and connector edits. Test stale revisions, empty scenes and reopened cuts in `ProductionCutCommandTests` and `StudioConnectorTests`. Run `CaptionCommandTests` for the separate training CLI. See the [Terminal appendix](app/docs/manual/Manual.md#optional-appendix-for-terminal-users) and use the installed executable’s `production --help` or `caption --help` for its accepted flags.
- Test geometry in `app/PrevisCore/Tests` and compositing and export in `app/Tests/ShotsMediaTests`. The separate [shots-export guide](app/docs/shots/COMMAND-LINE.md) describes headless Blockout packages.

 [Product](app/PRODUCT.md) and [Design](app/DESIGN.md) explain the intended experience. Preserve [accepted decisions](docs/ADR-LOG.md) and their wording. Propose changes for owner approval.

## Shared contracts

- Use the same Swift logic for the window, native commands and MCP tools. Change the owning file once. The [model table](docs/model-table.md) serves Swift and Python. [ServerlessRenderRoute.swift](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift) owns render routes. Test both consumers when changing the model table.
- The [H3 writer](pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/h3-prompt-writing/) is bundled into ShotsMedia at build time. Keep LTX prompts in `LTXPromptSkill` and [training captions](app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/) in ConceptCore. Check compiled prompts and worker limits separately.
- Preserve the [ConceptCore invariants](app/docs/CORE-SPEC.md) for captioning, credentials and Hub writes.
- Keep private material, credentials and personal paths out of this public repo. Use synthetic fixtures. Get explicit approval before paid jobs, rentals, deployment or publication.

## Verification

Use [mise.toml](mise.toml) and the [CI jobs](.github/workflows/ci.yml) for tool versions. Run the smallest relevant offline suite, for example `swift test --package-path app --filter NativeH3SequenceTests`. CI also refuses code nobody uses and functions copied from another: run [code-checks.sh](.github/scripts/code-checks.sh) with `copies` or `python`, or with `swift` after a full test build. A deliberate exception goes in that tool’s configuration with its reason. Keep one reason to change per file. Split by ownership and user behaviour. A numbered continuation or a file split solely to clear the length limit needs review. After manual edits run `python3 scripts/manual.py` and `python3 -m unittest discover -s scripts/tests -p test_manual.py`. For release work use the `concept-studio` skill when available. [Build Help](scripts/build-manual.sh) runs inside [app assembly](scripts/build-app.sh) before signing.

Distinguish a proposal, merged source, deployed worker, live screening and public installer. Say which revision and environment the evidence covers.

## Pull requests

**Every substantial PR must update [ROADMAP.md](ROADMAP.md) in that same PR.** This includes features, fixes, retirements, substantial test or infrastructure changes and new evidence that changes what we can claim. Update the relevant work item. Record its status, next decision deadline, verification and remaining work. Distinguish a merge, a live screening and a public release. Link the evidence when possible.

Reviewers check this rule on every substantial PR. Stale text or a placeholder does not satisfy it. A typo or formatting-only patch needs no entry.
