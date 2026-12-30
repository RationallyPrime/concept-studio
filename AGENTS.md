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

Start with the [engineering map](docs/ENGINEERING.md#code-and-test-map) for feature ownership and focused tests. The [CLI guide](docs/CLI.md) covers saved cuts, screenplay queries and training captions. [Product](app/PRODUCT.md) and [Design](app/DESIGN.md) explain the intended experience. Preserve [accepted decisions](docs/ADR-LOG.md) and their wording. Propose changes for owner approval.

## Shared contracts

- Use the same Swift logic for the window, native commands and MCP tools. Change the owning file once. The [model table](docs/model-table.md) serves Swift and Python. [ServerlessRenderRoute.swift](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift) owns render routes. Prompt and caption sources are in [Engineering](docs/ENGINEERING.md).
- Preserve the [ConceptCore invariants](app/docs/CORE-SPEC.md) for captioning, credentials and Hub writes.
- Keep private material, credentials and personal paths out of this public repo. Use synthetic fixtures. Get explicit approval before paid jobs, rentals, deployment or publication.

## Verification

Use [mise.toml](mise.toml) and the [CI jobs](.github/workflows/ci.yml) for tool versions. Run the smallest relevant offline suite, for example `swift test --package-path app --filter NativeH3SequenceTests`. Keep one reason to change per file. Split by ownership and user behaviour. A numbered continuation or a file split solely to clear the length limit needs review. After manual edits run `python3 scripts/manual.py` and `python3 -m unittest discover -s scripts/tests -p test_manual.py`. For release work use the `concept-studio` skill when available. [Build Help](scripts/build-manual.sh) runs inside [app assembly](scripts/build-app.sh) before signing.

Distinguish a proposal, merged source, deployed worker, live screening and public installer. Say which revision and environment the evidence covers.

## Pull requests

**Every substantial PR must update [ROADMAP.md](ROADMAP.md) in that same PR.** This includes features, fixes, retirements, substantial test or infrastructure changes and new evidence that changes what we can claim. Update the relevant work item. Record its status, next decision deadline, verification and remaining work. Distinguish a merge, a live screening and a public release. Link the evidence when possible.

Reviewers check this rule on every substantial PR. Stale text or a placeholder does not satisfy it. A typo or formatting-only patch needs no entry.
