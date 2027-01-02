# ConceptStudio

A native Mac app for directing generative films. Rehearse the camera move, render a few performances and cut between them. Keep the cast, clothes, props and locations together so the next scene starts with familiar faces.

**[Download the latest Mac installer](https://github.com/RationallyPrime/concept-studio/releases/latest)** · [Illustrated 1.3 manual (PDF)](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-User-Manual.pdf) · [CLI](#work-from-terminal) · [Build from source](#build-from-source) · [Roadmap](ROADMAP.md)

## Install on macOS

You'll need an Apple silicon Mac running macOS 15 or later. Download the signed, notarised disk image from the release page, open it and drag **ConceptStudio** into **Applications**. To check which version you have, select the app in Finder and press ⌘I.

**Or let your AI app do it.** Give an AI app on your Mac, such as Claude, ChatGPT or Codex, [this page](plugins/conceptstudio/skills/conceptstudio/SKILL.md) and say *Set up ConceptStudio for me*. You still accept the terms, sign in and add money yourself.

The [City Lights disk image](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-City-Lights.dmg) includes the illustrated manual and four checkpoints in **Manual and exercises**. Copy this folder before ejecting the disk. The original 1.3 app opens the earlier guide from Help. See [what’s new in 1.3](#whats-new-in-13).

## Make your first cut

In *City Lights*, Nora steps onto a rooftop. Do you want the audience to see the skyline first or catch the look on her face? Try both cuts on your Mac, without an account or a paid render.

1. Download [03 · Edit](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/City-Lights-03-Edit.zip) or use **Download City Lights** in the illustrated guide on the City Lights disk image. Unzip the practice project in Finder.
2. Choose **File → Open project…**, select the unpacked folder and open **Rooftop scene**.
3. Under **Arrival → Takes**, select **Take 3** and click **Compare in Take review**. Put Take 1 and Take 3 side by side. Choose the framing you prefer, open **Edit** and play the cut from *Skyline* through *Arrival* to *Railing*.

![Two framings of Nora on the rooftop in City Lights, compared at the same point in the shot](docs/images/readme-city-lights.png)

To build the film yourself, follow chapters 2–4 in Help. Chapters 5–6 are optional paid rendering. Chapter 7 adds the rooftop to the same film. The [manual source](app/docs/manual/Manual.md) follows the latest code. The build adds the illustrations, four project checkpoints and Nora’s source pictures.

## From a first shot to a finished film

A production holds scenes in story order. Each shot can have many takes. Use a shot twice in the edit and you can trim each appearance differently. Choose another take and both placements switch together. **Approve** records your verdict. **Choose** puts the take in the cut.

| In the studio | What you can do |
| --- | --- |
| **Cast & World** | Keep people, outfits, props and places in a shared World. Audition a voice or prepare a reusable reference pack (RefPack) for H3. |
| **Blockout** | Place people and objects, move the camera and play through the staging before paying for a render. |
| **Setup** | Describe the action. Guide it with a first or last frame, or build a longer take. Choose MiniMax H3 or LTX-2.5 per shot under **Advanced**. |
| **Takes** | Compare performances blind, repair a detail or keep a section. **Restyle…** makes a new shot from a chosen H3 take and leaves the original cut intact. |
| **Edit** | Review the cut, check the sound and export an H.264 or ProRes movie, separate clips or a timeline with media for Final Cut or Resolve. |

### Rendering and costs

Planning, rehearsal, editing and export run on your Mac. Checking accounts is free. Studio shows an execution estimate before you submit a render or a RefPack build. Prompt drafts, stills, voice auditions and captions can incur separate provider charges.

[RunPod Serverless](app/docs/SERVERLESS-RENDER.md) handles H3 takes, eligible sequences and rerolls, repairs, finishing, LTX-2.5 clips and drafts, and RefPack builds. Training and some specialised tools use an hourly rental. Check the price before starting it. Idle time costs money. Save your results before stopping the rental. See [account setup](app/docs/manual/Manual.md#connect-accounts), [cost controls](app/docs/manual/Manual.md#manage-cost-and-storage) and [job recovery](app/docs/manual/Manual.md#recover-a-job-after-a-lost-connection).

### Train an adapter

Choose **File → Try the demo** to practise with 24 sample photos and simulated cloud services. For your own project, bring in images or video from Finder, Photos or Hugging Face. Check for duplicates, crop or mask the subject, review the captions and train a LoRA to teach a model a person, object, movement or style. On supported recipes you can compare samples as training progresses and keep a promising checkpoint.

| Review captions beside the pictures | Track a training run |
| --- | --- |
| ![Training pictures and their captions](docs/images/readme-review.png) | ![Learning curves during training](docs/images/readme-monitor.png) |

## Explore a World

[Lanternfall on Hugging Face](https://huggingface.co/datasets/RationallyPrime/Lanternfall-World) is a separate library. Choose **Download a World…** in **Cast & World** and enter `RationallyPrime/Lanternfall-World`. Choose **Use another World…** in a fresh production to explore the people, locations and props. The repository also includes a local copy with the style reference.

## Work from Terminal

Follow the [Terminal appendix](app/docs/manual/Manual.md#optional-appendix-for-terminal-users) to edit and export *City Lights* or check a captioning job. For the commands available in your installed version, run

```sh
APP="/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio"
"$APP" production --help
"$APP" caption --help
```

## Coming after 1.3

This is on `main` and not in the installer yet. [Build from source](#build-from-source) to try it. The [manual](app/docs/manual/Manual.md#whats-new-since-13) describes it, and the [roadmap](ROADMAP.md#film-and-agents-release) says what still needs a live check.

- Connect RunPod with a code sent to your email. Choose the language models for every job from one list, including Grok and Muse.
- Undo works across the whole film and is still there after you quit.
- One search box finds words in shots, takes, notes, the script, Cast & World and captions.
- The buttons that ask a model read more of your film. **Director’s note…** takes any remark about a take and drafts a fix for you to accept.
- An AI app can set Studio up with you, work on a film and start renders within an amount you approve.
- Private RefPacks reach the render worker as links that expire, so you no longer paste a Hugging Face token.
- Make pictures with Grok Imagine or Muse Image, and audition Grok’s voices.
- Full H3 takes render faster on the RTX 5090, still at 30 steps.

## What’s new in 1.3

This version includes a fix for opening projects from Finder and smaller native H3 worker images.

- Open a delivered take in Finder, navigate pictures in Review with the arrow keys and choose a hosted Cockpit writer under the scene description.
- Gemini captioning defaults to Helium for new setups. Studio keeps saved model choices.
- Turning on Adult content starts both training destinations as private. [Check their visibility](app/docs/manual/Manual.md#run-the-training-job) before publishing.
- Start a scene or a shot from a [Fountain screenplay](app/docs/manual/Manual.md#follow-the-script-through-the-cut). See which passages the cut covers and follow a line to its approved performance.
- [Connect an AI app](app/docs/manual/Manual.md#connect-an-ai-app) to read and edit saved films and training captions. The connector can see your script, pictures and selected frames. In 1.3 it can’t render or spend money.
- Use Serverless for H3 Image, timed guides, Ingredients, Pixel 2× and Cockpit. [Full scene](app/docs/SOLAR-RENDERER.md) follows a Blockout rehearsal. Add sound locally, rebuild a detail with ReFrame or animate a speaker from a recorded line.

## Build from source

Release packaging uses `uv` and Pango for the printable manual alongside Pandoc for HTML.

Requires **macOS 15 or later** and Xcode 26.2 or later (Swift 6.2.3).

```sh
git clone https://github.com/RationallyPrime/concept-studio.git
cd concept-studio
scripts/build-app.sh debug
open app/dist/ConceptStudio.app
```

## Explore the project

- [Product](app/PRODUCT.md) · [Design](app/DESIGN.md) · [Contributing](AGENTS.md)
- [Models and recipes](docs/model-table.md) · [Serverless rendering](app/docs/SERVERLESS-RENDER.md) · [GPU services](pod/README.md)
- [Terms](TERMS.md) · [Privacy](PRIVACY.md) · [Third-party licences](THIRD-PARTY-LICENSES.md) · [Roadmap](ROADMAP.md)

## Licence

ConceptStudio is [MIT licensed](LICENSE). Bundled dependency notices are listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md) and readable offline inside Help → Credits. The Shots workspace is derived from [Blockout](https://github.com/wassermanproductions/blockout) by Sam Wasserman ([wassermanproductions.com](https://wassermanproductions.com)), licensed under Apache-2.0. Model licences and gated-access requirements are listed in the [model table](docs/model-table.md) and shown inside the app before training.
