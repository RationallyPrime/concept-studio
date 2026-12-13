# ConceptStudio

**Teach an image or video model something new from your own photos or clips—a person, a pet, an object, a style, or a movement. Everything runs from a native Mac app, with no graphics card, no terminal, and no machine-learning background needed.**

ConceptStudio takes you from a folder of examples (or your Apple Photos library) to a trained model adapter (LoRA). Curate your media, define what the model should learn, generate captions with your choice of AI, train on a cloud GPU with a spending cap, and compare the result against the base model—all in one sandboxed Mac app.

| Make every caption count | Watch your model learn |
| --- | --- |
| ![Review captions beside your training images](docs/images/readme-review.png) | ![Follow training with live learning curves](docs/images/readme-monitor.png) |

**[Roadmap · The Reykjavík Festival of Impossible Shots](ROADMAP.md)** — Why a teaspoon, a windowpane suit and a fifteen-metre dragon are on the same call sheet.

## Install on macOS

ConceptStudio ships as a **signed, notarised `.dmg`** for **macOS 15 or later** (Apple Silicon). No Xcode, no cloning, no terminal.

1. Download the latest **`ConceptStudio-*.dmg`** from [**GitHub Releases**](https://github.com/RationallyPrime/concept-studio/releases/latest).
2. Open the disk image and drag **ConceptStudio** into **Applications**.
3. Launch the app and choose **Open the demo** to walk through the complete workflow—curation, mapping, captioning, review, publishing, simulated cloud GPU rental, training, and comparison—using 24 bundled practice photos, with no accounts and no spending.

Prefer to build from source? See [Build from source](#build-from-source) below.

## What it does

- **Prepare and restore your training set.** Drag folders, images, or clips from Finder straight onto Images, drop a reference photo onto a concept, browse your Apple Photos Smart Albums, User Albums, and folders right inside the app (with optional on-device face matching inside any album, live per-item progress that skips unreadable items without aborting the batch, and Apple's system Photos picker one click away for People search or Limited access), or pull from a Hugging Face dataset URL down to a specific subfolder. On-device checks cluster exact and near-duplicates (*keep the best of each group*), flag blurry faces, warn about readable text or logos, and bring exposure and colour outliers into line without modifying your originals. Drag a crop around your subject, paint a loss mask to exclude unwanted regions, trim video clips to the exact frame grid your model expects, or upscale and restore low-resolution images and clips with SeedVR2 on a cloud GPU (side-by-side preview, one-click *Put back original*).
- **Built-in AI assistance, mapping, and review.** Use **Draft boundary with AI** in the Concept editor—describe your goal in plain English to draft what the trigger holds versus what captions describe, then review and confirm. Ask your chosen vision model to review up to 48 sampled photos or clips before you spend on training, returning concrete advice on dataset quality and variety. Identify your subject across photos with local face matching on your Mac or **9-up numbered contact sheets**, confirm matches in batches with Undo, and set uncertain samples aside as *Not sure* (`⌘/`). Captions follow a swappable [Agent Skill](https://agentskills.io) with seven model-specific profiles: stream captions live, add a second model to review and revise them, compare two captioning models side by side, and triage prints in Review—click a print to edit beside the media, double-click or press Space for full-size view, Shift-click to select a range or ⌘-click to add or remove individual prints, filter to **Not final**, advance automatically on **Mark final**, undo a single-sample re-caption in one click, and lock finished captions as **Final**.
- **Use the AI you already have—no API key needed to start.** Choose **Continue with ChatGPT** to sign in with an eligible ChatGPT plan through your browser (no API key required; never silently falls back to API-key billing). Connect **OpenRouter** with one-click browser sign-in and live in-app credit tracking, or use **Vercel AI Gateway** or **Pydantic AI Gateway** to access major providers behind one account. Direct keys for Google Gemini (native video), Anthropic Claude, and OpenAI also work—or point at your own **vLLM** server, or spin up a captioning model on a rented 32 GB GPU directly from the app.
- **Learn as you go with a dual-layer glossary.** **233 searchable definitions** are woven into every screen—via a **Definitions** button on every screen (including Shots), inline definition strips beside complex controls (evaluation reports, upscaling, loss masks, and advanced training controls), and clickable terms in the built-in training guide. Switch any entry between **`Plain language`** (for newcomers) and **`Show me the good stuff`** (deeper mechanics, related terms, and cited papers).
- **Tested recipes out of the box, full control when you want it.** The seven verified recipes cover **FLUX.1-dev**, **Z-Image**, **Qwen-Image-2.1**, **Krea 2**, **LTX-2.3**, **LTX-2.5**, and **MiniMax H3** (stills or clips, with optional audio training). The separate H3 Image recipe is unverified. Turn on **Advanced user** in Settings to access 19 additional models and one additional trainer pairing (26 models and 27 pairings in total), full training controls, multi-concept LoRAs, custom captioning servers, and key-only SSH + `rsync` (cloud GPU training always runs on ConceptStudio's pre-built, vetted container images). Measure what you taught with matched base-vs-LoRA renders on fixed seeds—scored for identity, bleed, style similarity, and prompt adherence—and run portable comparisons later on a fresh GPU from any saved or published LoRA. A separate **Shots** workspace lets you block 3D video shots over camera-matched plates and export guide packages for ComfyUI and MiniMax H3.
- **Native Mac craft, money safety, and privacy.** Sandboxed macOS 15 app with zero subprocesses; credentials are stored in your Mac’s Keychain and kept out of project folders. For pod self-stop, the app prefers a provider-injected key and sends an account key only to a verified Secure Cloud GPU running an official ConceptStudio image. Compare live RunPod hourly prices before renting, set per-run and whole-pod spending caps plus an idle stop, keep stopped GPUs with their model caches, and review unsaved outputs before deleting a GPU disk. A lower rental limit set with podctl also applies in the Mac app. *(Watchdog-capable ConceptStudio pod images on verified Secure Cloud GPUs—or pods provisioned with a pod-scoped RunPod stop key—enforce spending caps and idle stops directly on the cloud GPU even if your Mac sleeps or ConceptStudio closes, keeping any finished LoRA on the pod's disk until you reconnect. Community Cloud GPUs and older pod images enforce pod-level stops from your Mac while ConceptStudio stays open, which also stays active as a fallback.)* Sign in with Hugging Face in your browser with private-by-default publishing—or upload up to 20 GiB straight from your Mac to the GPU without a dataset account. Adult-content projects get explicit captioning guidance and locked-private publishing.

| Choose a cloud GPU before renting | Look up a term while you work |
| --- | --- |
| ![Cloud GPU choices and hourly prices before rental](docs/images/readme-cloud-gpu.png) | ![Definitions open beside the Review contact sheet](docs/images/readme-glossary.png) |

## Proven in practice

ConceptStudio runs full training workflows end to end and is backed by 2,800+ automated tests across Swift and Python. Highlights from recorded runs: a **10,004-step Qwen-Image-2.1** run through the signed, notarised Mac app (including 40 generated and captioned class images, private Hugging Face publication, and automatic idle stop) finished in **1 h 19 min for US$3.99** of GPU compute; **3,000-step MiniMax H3** runs trained 69-image likeness adapters in ~72 min for ~US$3 alongside verified H3 clip training without audio supervision; and **LTX-2.3** and **LTX-2.5** trained and rendered matched video comparisons on a **32 GB RTX 5090**. In a single-run benchmark on 69 confirmed multi-subject photos, **3 × 3 contact-sheet mapping** matched exact concept presence on **68 of 69** photos in 174 s (2.32× faster than single-image requests at 63 of 69 in 405 s), while local Mac face matching processed all 69 photos in **6.00 s**—decisive and correct on 30 of 69, with zero false-positive match bands across 60 confirmed absences. Full receipts live in [APP-STATUS.md](app/docs/APP-STATUS.md), [CORE-STATUS.md](app/docs/CORE-STATUS.md), and [POD-STATUS.md](pod/docs/POD-STATUS.md).

## Command-line captioning (`concept-captioner`)

**`concept-captioner`** brings the same captioning workflow to Python and the terminal. Read images or clips from a local folder or Hugging Face dataset, generate model-specific captions, and write sidecars or update the dataset—sharing the exact same project files as the Mac app.

```sh
uv venv
uv pip install -e ".[hf]"
.venv/bin/concept-captioner --help
```

See the [CLI guide](docs/CLI.md) for providers, gateways, custom skills, profiles, and reruns.

## Build from source

Requires **macOS 15 or later** and Xcode:

```sh
git clone https://github.com/RationallyPrime/concept-studio.git
cd concept-studio
scripts/build-app.sh debug
open app/dist/ConceptStudio.app
```

[Running ConceptStudio](app/docs/RUNNING.md) covers setup, accounts, cloud GPU costs, signing, notarisation, and `.dmg` packaging.

## Explore the project

- [App brief](app/docs/APP-BRIEF.md) · [Running guide](app/docs/RUNNING.md) · [Models, recipes & licences](docs/model-table.md) · [CLI guide](docs/CLI.md)
- [Mapping benchmark](app/docs/MAPPING-BENCHMARK.md) · [Clip caption benchmark](app/docs/CLIP-CAPTION-BENCHMARK.md) · [Engineering](docs/ENGINEERING.md) · [GPU services](pod/README.md)
- [Captioning contract](app/docs/CORE-SPEC.md) · [Pod contract](pod/docs/POD-SPEC.md) · [Decision log](docs/ADR-LOG.md)
- [App status](app/docs/APP-STATUS.md) · [Captioning status](app/docs/CORE-STATUS.md) · [GPU status](pod/docs/POD-STATUS.md) · [Serverless rendering](app/docs/SERVERLESS-RENDER.md)
- [Terms](TERMS.md) · [Privacy](PRIVACY.md) · [Third-party licences](THIRD-PARTY-LICENSES.md) · [Roadmap](ROADMAP.md)

## Licence

ConceptStudio is [MIT licensed](LICENSE). Bundled dependency notices are listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md) and readable offline inside Help → Credits. The Shots workspace is derived from [Blockout](https://github.com/wassermanproductions/blockout) by Sam Wasserman ([wassermanproductions.com](https://wassermanproductions.com)), licensed under Apache-2.0. Model licences and gated-access requirements are listed in the [model table](docs/model-table.md) and shown inside the app before training.
