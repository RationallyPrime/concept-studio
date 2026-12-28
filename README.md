# ConceptStudio

A native Mac app for directing generative films. Rehearse the camera move, render a few performances and cut between them. Keep the cast, clothes, props and locations together so the next scene starts with familiar faces.

**[Download the latest Mac installer](https://github.com/RationallyPrime/concept-studio/releases/latest)** · [User manual](app/docs/manual/Manual.md) · [Build from source](#build-from-source) · [Roadmap](ROADMAP.md)

## Install on macOS

You'll need an Apple silicon Mac running macOS 15 or later. Download the signed, notarised disk image from the release page, open it and drag **ConceptStudio** into **Applications**. To check which version you have, select the app in Finder and press ⌘I.

This page describes **1.2**. The [release notes](https://github.com/RationallyPrime/concept-studio/releases) list the features in each download.

## Make your first cut

In *City Lights*, Nora steps onto a rooftop. Do you want the audience to see the skyline first or catch the look on her face? Try both cuts on your Mac, free of charge.

1. Go to **Help → ConceptStudio Help → User manual** and choose **Download City Lights**. Unzip the practice project in Finder.
2. Choose **File → Open project…**, select the unpacked folder and open **Rooftop scene**.
3. Under **Arrival → Takes**, compare the three framings. Choose one, open **Edit** and play the cut from *Skyline* through *Arrival* to *Railing*.

![Two framings of Nora on the rooftop in City Lights, compared at the same point in the shot](docs/images/readme-city-lights.png)

## From a first shot to a finished scene

| In the studio | What you can do |
| --- | --- |
| **Cast & World** | Pair a character with different outfits and places. Collect pictures, clips or sound in a reusable H3 reference pack (RefPack). |
| **Blockout** | Place people and objects, move the camera and play through the staging before paying for a render. |
| **Setup** | Describe the action. Guide it with a first or last frame, or build a longer take. Choose MiniMax H3 or LTX-2.5 per shot under **Advanced**. |
| **Takes** | Compare performances, keep a section or try another look. **Restyle…** makes a new shot from a chosen H3 take and leaves the original cut intact. |
| **Edit** | Split and trim shots, check the sound and export an H.264 or ProRes movie, separate clips or a timeline with media for Final Cut or Resolve. |

### Rendering and costs

Plan and edit locally. For a new render, connect your own accounts and check the cost in **Compute**. [RunPod Serverless](app/docs/SERVERLESS-RENDER.md) handles individual H3 jobs, LTX-2.5 drafts and RefPack builds. Adapters train on a GPU you rent by the hour, and a few advanced render tools still need one. A rental costs money while it sits idle. Check that your takes have reached the Mac before stopping it. [Accounts, storage and spending limits](app/docs/RUNNING.md)

### Train an adapter

Choose **Open the demo** in Welcome to practise with 24 sample photos and simulated cloud services. For your own project, bring in images or video from Finder, Photos or Hugging Face. Check for duplicates, crop or mask the subject, review the captions and train a LoRA to teach a model a person, object, movement or style. On supported recipes you can compare samples as training progresses and keep a promising checkpoint.

| Review captions beside the pictures | Track a training run |
| --- | --- |
| ![Training pictures and their captions](docs/images/readme-review.png) | ![Learning curves during training](docs/images/readme-monitor.png) |

### Work from Terminal

The [native commands](app/docs/manual/Manual.md#optional-appendix-for-terminal-users) can inspect a saved edit, choose a take, trim a placement and export a scene. Open the project folder once in the app to grant access, then close it before changing the cut from Terminal.

## Build from source

Requires **macOS 15 or later** and Xcode 26.2 or later (Swift 6.2.3).

```sh
git clone https://github.com/RationallyPrime/concept-studio.git
cd concept-studio
scripts/build-app.sh debug
open app/dist/ConceptStudio.app
```

[Running ConceptStudio](app/docs/RUNNING.md) covers setup, accounts, cloud GPU costs, signing, notarisation, and `.dmg` packaging.

## Explore the project

- [App brief](app/docs/APP-BRIEF.md) · [Running guide](app/docs/RUNNING.md) · [Models, recipes & licences](docs/model-table.md)
- [Mapping benchmark](app/docs/MAPPING-BENCHMARK.md) · [Clip caption benchmark](app/docs/CLIP-CAPTION-BENCHMARK.md) · [Engineering](docs/ENGINEERING.md) · [GPU services](pod/README.md)
- [Captioning contract](app/docs/CORE-SPEC.md) · [Pod contract](pod/docs/POD-SPEC.md) · [Decision log](docs/ADR-LOG.md)
- [App status](app/docs/APP-STATUS.md) · [Captioning status](app/docs/CORE-STATUS.md) · [GPU status](pod/docs/POD-STATUS.md) · [Serverless rendering](app/docs/SERVERLESS-RENDER.md)
- [Terms](TERMS.md) · [Privacy](PRIVACY.md) · [Third-party licences](THIRD-PARTY-LICENSES.md) · [Roadmap](ROADMAP.md)

## Licence

ConceptStudio is [MIT licensed](LICENSE). Bundled dependency notices are listed in [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md) and readable offline inside Help → Credits. The Shots workspace is derived from [Blockout](https://github.com/wassermanproductions/blockout) by Sam Wasserman ([wassermanproductions.com](https://wassermanproductions.com)), licensed under Apache-2.0. Model licences and gated-access requirements are listed in the [model table](docs/model-table.md) and shown inside the app before training.
