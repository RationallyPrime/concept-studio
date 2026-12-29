# ConceptStudio

A native Mac app for directing generative films. Rehearse the camera move, render a few performances and cut between them. Keep the cast, clothes, props and locations together so the next scene starts with familiar faces.

**[Download the latest Mac installer](https://github.com/RationallyPrime/concept-studio/releases/latest)** · [Illustrated manual](#make-your-first-cut) · [CLI](docs/CLI.md) · [Build from source](#build-from-source) · [Roadmap](ROADMAP.md)

## Install on macOS

You'll need an Apple silicon Mac running macOS 15 or later. Download the signed, notarised disk image from the release page, open it and drag **ConceptStudio** into **Applications**. To check which version you have, select the app in Finder and press ⌘I.

The [1.2 installer](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0) includes the illustrated manual and a practice film. The [source checkout](#build-from-source) includes [newer features](#after-12) as well.

## Make your first cut

In *City Lights*, Nora steps onto a rooftop. Do you want the audience to see the skyline first or catch the look on her face? Try both cuts on your Mac, without an account or a paid render.

1. Go to **Help → ConceptStudio Help → User manual** and choose **Download City Lights**. Unzip the practice project in Finder.
2. Choose **File → Open project…**, select the unpacked folder and open **Rooftop scene**.
3. Under **Arrival → Takes**, select **Take 3** and click **Compare in Take review**. Put Take 1 and Take 3 side by side. Choose the framing you prefer, open **Edit** and play the cut from *Skyline* through *Arrival* to *Railing*.

![Two framings of Nora on the rooftop in City Lights, compared at the same point in the shot](docs/images/readme-city-lights.png)

For your own first shot, follow chapters 2–6 in Help. The [manual source](app/docs/manual/Manual.md) follows the latest code. The build adds the illustrations and practice ZIP.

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

In 1.2, [RunPod Serverless](app/docs/SERVERLESS-RENDER.md) handles H3 takes, eligible sequences and rerolls, repairs, finishing, LTX-2.5 clips and drafts, and RefPack builds. Training and some specialised tools in 1.2 use an hourly rental. Check the price before starting it. Idle time costs money. Save your results before stopping the rental. See [account setup](app/docs/manual/Manual.md#connect-accounts), [cost controls](app/docs/manual/Manual.md#manage-cost-and-storage) and [job recovery](app/docs/manual/Manual.md#recover-a-job-after-a-lost-connection).

### Train an adapter

Choose **Open the demo** in Welcome to practise with 24 sample photos and simulated cloud services. For your own project, bring in images or video from Finder, Photos or Hugging Face. Check for duplicates, crop or mask the subject, review the captions and train a LoRA to teach a model a person, object, movement or style. On supported recipes you can compare samples as training progresses and keep a promising checkpoint.

| Review captions beside the pictures | Track a training run |
| --- | --- |
| ![Training pictures and their captions](docs/images/readme-review.png) | ![Learning curves during training](docs/images/readme-monitor.png) |

### Work from Terminal

Use [`ConceptStudio production`](docs/CLI.md) to inspect a cut, review costs, choose a take, trim one placement or export a film. [`ConceptStudio caption`](docs/CLI.md#caption--validate-inspect-and-run-training-captions) checks a training job, previews prompts and captions a collection.

## After 1.2

The source includes the Finder open fix, smaller native H3 worker images and the following changes since [the 1.2 release](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0).

- Start a scene or a shot from a [Fountain screenplay](app/docs/manual/Manual.md#follow-the-script-through-the-cut). See which passages the cut covers and follow a line to its approved performance.
- [Connect an AI app](app/docs/manual/Manual.md#edit-with-an-ai-app) to inspect and edit saved films. The connector can see selected frames and script text. It cannot submit paid work.
- Use Serverless for H3 Image, timed guides, Ingredients, Pixel 2× and Cockpit. [Full scene](app/docs/SOLAR-RENDERER.md) follows a Blockout rehearsal. Add sound locally, rebuild a detail with ReFrame or animate a speaker from a recorded line.

## Build from source

Requires **macOS 15 or later** and Xcode 26.2 or later (Swift 6.2.3).

```sh
git clone https://github.com/RationallyPrime/concept-studio.git
cd concept-studio
scripts/build-app.sh debug
open app/dist/ConceptStudio.app
```

[Building and releasing ConceptStudio](app/docs/RUNNING.md) covers signing, notarisation, updates and `.dmg` packaging.

## Explore the project

- [Product](app/PRODUCT.md) · [Design](app/DESIGN.md) · [Engineering](docs/ENGINEERING.md) · [Contributing](AGENTS.md)
- [Release guide](app/docs/RUNNING.md) · [Models and recipes](docs/model-table.md) · [Serverless rendering](app/docs/SERVERLESS-RENDER.md) · [GPU services](pod/README.md)
- [Terms](TERMS.md) · [Privacy](PRIVACY.md) · [Third-party licences](THIRD-PARTY-LICENSES.md) · [Roadmap](ROADMAP.md)

## Licence

ConceptStudio is [MIT licensed](LICENSE). Bundled dependency notices are listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md) and readable offline inside Help → Credits. The Shots workspace is derived from [Blockout](https://github.com/wassermanproductions/blockout) by Sam Wasserman ([wassermanproductions.com](https://wassermanproductions.com)), licensed under Apache-2.0. Model licences and gated-access requirements are listed in the [model table](docs/model-table.md) and shown inside the app before training.
