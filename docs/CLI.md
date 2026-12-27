# Caption from Terminal

The macOS app and the `ConceptStudio caption` command use the same Swift code in ConceptCore. Open [Running ConceptStudio](../app/docs/RUNNING.md) for the app workflow. The [retired Python package](ADR-LOG.md#adr-0008--retiring-the-python-captioner-and-hex-filename-reference-recovery) is available in Git history at `0a39d662`.

## Check a job without paying for inference

From a checkout on a Mac with the project’s Swift toolchain, build the executable and inspect the example.

```sh
swift build --package-path app --product ConceptStudio
studio="$(swift build --package-path app --show-bin-path)/ConceptStudio"
"$studio" caption --help
"$studio" caption validate app/Examples/job.example.yaml
"$studio" caption show-prompt app/Examples/job.example.yaml solo.png
"$studio" caption show-prompt app/Examples/job.example.yaml solo.png --critic
```

The [example](../app/Examples/job.example.yaml) has three samples. Two have trigger mappings. One is deliberately unmapped. Validation checks the job and selected instructions. Prompt inspection prints what the model would receive for a mapped sample. Neither checks the pixels in that sample.

For an installed copy, set `studio=/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio`. The signed app’s sandbox still applies. Use a project folder Studio can access or the checkout executable.

## Choose instructions

Choose the profile for the **model being trained**. H3 Image uses `h3-image`. For the H3 video model use `h3-still` with stills and `h3-video` with clips. T2VA, I2VA, FL2VA and L2VA describe how the model receives input. See the [bundled profiles](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/references/profiles) for the full list.

The job specifies the trigger, the concept it should represent and a locator for each mapped sample. Use a null mapping when a sample needs review. Keep clothing, lighting and other details outside the learned concept explicit. A consistent caption cannot separate identity from a garment if every example shows the same outfit.

A project can name its own `skill` directory or Markdown `profile`. Job paths resolve from the job’s directory. Command-line overrides `--skill DIR` and `--profile NAME_OR_PATH` resolve from the working directory. Use the same overrides when validating, viewing and running.

## Shared project folder

The CLI and ConceptStudio use the same project layout and file contract:

```text
my-project/
  job.yaml              concepts, per-sample mappings, skill/profile and endpoints
  images/
    0001.png
    0001.txt            caption
    0001.json           response record, including source: human for final edits
  skill/<name>/         optional project-owned custom skill
  references/           ConceptStudio only: reference images; never published
  results/<run-id>/     ConceptStudio only: downloaded training result
  .conceptstudio/       ConceptStudio only: local settings, caches and edit backups
```

## Check selection and run

From the project folder, inspect the selection first.

```sh
"$studio" caption run job.yaml --images images --out images --dry-run
```

Check the source count, selected count, missing mappings and destination. A dry run can contact the Hub for a remote source. It stops before model inference. Use `--only SAMPLE_ID` to narrow the selection. Confirm a nonzero selected count.

When you have approved the model cost and configured credentials, remove `--dry-run`. The captioner and optional critic use the job endpoints. The command accepts `--endpoint PROVIDER:MODEL`, `--critic-endpoint PROVIDER:MODEL` and `--concurrency N`. Keep credentials in the environment. Use `--overwrite` only when you intend to replace existing work. Inspect `_summary.json`, the caption text and the corresponding response records.

## Hugging Face datasets

Use `HF_TOKEN` or a saved token from `hf auth login`. Keep job and caption destinations private. The [native command](../app/Sources/ConceptStudio/Caption/CaptionCommand.swift) checks write access before committing.

| Purpose | Command after `"$studio" caption` |
| --- | --- |
| Download a dataset | `hf pull --repo OWNER/NAME --to DIR` |
| Download a saved job | `hf fetch-job --repo OWNER/NAME --to JOB` |
| Publish a job to a private dataset | `hf push-job JOB --repo OWNER/NAME` |
| Preview local caption write-back | `hf write-back --images DIR --repo OWNER/NAME --no-push` |
| Inspect a remote selection | `run JOB --repo OWNER/NAME --out DIR --dry-run` |

Use `--revision REV` to pin the input. Check `caption --help` for column and commit options. Remove `--no-push` only for intended writes. A caption run with `--no-push` can still run paid caption inference. Only `--dry-run` skips that inference.

## Video evidence

Supply the exact training segment. A sampled image sheet can show composition and movement between frames. A speech transcript or a claim of silence needs audio evidence. Check the selected provider and target model before captioning clips. See the [training policy](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/SKILL.md) and [source notes](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/references/sources.md).
