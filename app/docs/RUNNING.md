# Running ConceptStudio

**Open ConceptStudio and turn your photos and clips into a trained image or video model adapter.**
Prepare your examples, generate captions, train on a cloud GPU and bring the LoRA home—all in
one Mac app. ConceptStudio runs on **macOS 15 or newer**, with no terminal or local GPU required.

The release is signed and notarised for macOS. Open ConceptStudio from Finder and approve
Keychain access when asked to connect your saved accounts. Choose **Open the demo** to explore
the workflow, or **Train an adapter** / **Start a scene** to work with your own media.

## App updates

Copy ConceptStudio from the disk image into Applications before opening it. In a beta build
with updates, choose **ConceptStudio → Check for Updates…** to see the latest release and
its notes. The app also checks daily while it is running. To turn that off, open
**Accounts & settings → App updates** and switch off **Automatically check for updates each day**.
You can still check from the app menu. If your copy predates this menu, install the first
update-enabled disk image by hand.

**Install and Relaunch** asks the app to quit. If a cloud rental is running, the usual quit
prompt lets you decide what to do with it. Cancel keeps ConceptStudio open and the rental
running. The update can be retried later.

## Before you start

**Before you start** presents the terms of use and your sharing choice. Read the full terms
and privacy notice from the sheet or from **Help → ConceptStudio Help**. Both texts come
with the app and can be read offline. **Continue** accepts the terms for this version.
People who continued through the earlier reports-only sheet see the terms on update.
The sheet returns when either the terms or the privacy notice changes version. Earlier builds
recorded only the terms version, so the first update shows both documents once. Your sharing
choice stays as you left it. Reporting waits for **Continue**.

**Share usage and crash reports** starts on for a new installation. If you have already
chosen a setting, the sheet shows that choice. No reports are sent while the sheet is
waiting for Continue. **Quit** leaves without accepting. If work or a rented GPU is running,
Quit first asks what to do with it. Cancel that question and the sheet comes back. You
can change sharing in **Accounts & settings → Beta reports**. Both screens list the
event types and fields, including which information stays private.

**Show what was sent** shows the last 12 complete request bodies uploaded by this Mac.
You can select and copy their original JSON. An upload can reach a receiver that rejects it.
**Reset install ID** creates new identifiers for subsequent reports. Turning sharing off
cancels outstanding requests. Previously sent reports remain visible locally.

## First run: the offline demo

Choose **Open the demo** in Welcome to explore the complete workflow with 24 synthetic
portraits, prepared captions and simulated cloud services. The demo simulates the model and cloud services, uses no account credentials and incurs no charges.
To explore it entirely offline, turn off beta reports and automatic app updates. Its Demo badge stays visible; Apple Photos import is
disabled. Close the project to return to Welcome and connect your accounts.

1. **Images:** inspect the photographs. Exclude a sample and restore it with **Undo curation**.
   Open **Edit photo, crop, and colour**, then Cancel to keep the prepared captions matched to the images.
   Read the training introduction and prepared dataset advice.
2. **Concepts:** open **Edit concept** to explore the fictional person and trigger, NORA7.
   Advanced settings add multiple concepts and detailed caption instructions.
3. **Mapping:** inspect the prepared assignments and confirm a sample. Try a simulated model
   request. Style-only and motion-only projects skip this screen: those concepts apply to
   every training target.
4. **Captioning:** choose **Start captioning**. Try **Unusable**, **Failed** or **Rejected** to
   practise recovery; Rejected uses the optional reviewer. Return to **Success** and enable
   overwriting existing model captions to repeat a batch.
5. **Review:** edit a caption, mark it **Final** and save. Future model runs skip it. Compare
   captions or re-caption one or several unprotected samples.
6. **Publish:** choose **Simulate dataset upload** to prepare the project files locally.
   The demo dataset name carries through to training.
7. **Cloud GPU:** refresh offers, compare hourly prices, set a budget and rent a simulated GPU.
8. **Training:** inspect the model, settings and GPU plan, then choose **Start training**.
9. **Monitor:** follow the simulated learning curve, logs and saved settings. **Load settings
   for repeat** returns to Training. **Stop everything** ends the simulation. Base-versus-LoRA
   generation is available with a real trained result.

Use **Definitions** on any screen to explore its terms. Hover, click, or focus a term and press
Space or Return; Escape closes the definition. **Help → ConceptStudio Help** (⌘?) opens the
searchable glossary and full training introduction, even before you open a project. Switch
between **Plain language** and **Show me the good stuff** for the depth you want. Choose your
training model in the model picker and explore the techniques behind it in Help.

## A real project

Choose **Train an adapter** in Welcome (or **File → New adapter…**), name it in the macOS Save panel and choose its parent folder.
ConceptStudio remembers the last parent. An existing project opens; an unrelated existing
folder is refused. **Train from a Hugging Face dataset…** in Welcome’s more-options menu (or **File → New adapter from Hugging Face dataset…**) accepts
`owner/name` or a dataset URL, including `/tree/<revision>/<subfolder>`. Save the suggested
project name and location to start importing. Define the first concept on Concepts. The project folder holds your media, references, settings and
captions. Mark a caption **Final** to protect it from future model runs. Projects move between
the app and CLI using the [shared file formats](CORE-SPEC.md#project-folder). Credentials stay
in Keychain, separate from project files.

Open an existing project folder from Finder with **Open With → ConceptStudio**, drop it on
ConceptStudio’s Dock icon, or run `open -a ConceptStudio <folder>`. The app opens the project
and keeps its saved choices. An invalid folder explains what is missing and leaves the
current project open.

Open **Accounts & settings** to choose **Continue with ChatGPT**, **Connect OpenRouter** or a
manual account key. A single OpenRouter, Vercel AI Gateway or Pydantic AI Gateway key gives
access to its model catalog. Direct providers are available too. Add your RunPod API key in
the publishing and training section.

Choose **Sign in with Hugging Face** in Accounts & settings, Publish, Cloud GPU or Training. Your browser
asks permission to read your public profile, create and update repositories, and download gated
models you already have access to. The connection stays in Keychain; projects contain no
credentials. Gate approval and model licences still belong to your Hugging Face account. The default
training model (**FLUX.1-dev**, `black-forest-labs/FLUX.1-dev`) is gated on Hugging Face; accept its
licence on the model page before renting a GPU, or select an ungated model to train without a Hugging
Face account.

A pasted Hugging Face write token remains available under **Advanced user → Advanced: paste a
Hugging Face token**. Saving one explicitly switches the connection to that token. A browser
sign-in that cannot renew asks you to reconnect; it never silently selects an older token.
**Disconnect on this Mac** removes local credentials. **Manage connected apps** opens Hugging
Face's grant controls for revocation.

Saving a key checks account access without generating a caption. The **Captioning connection
test** uses your selected model and consumes that account's allowance. Captioning lists models
and their declared media capabilities; **Other model…** accepts custom model names. Changing
provider selects its default model. Gemini accepts both bare IDs and Google's `models/` prefix.
Your choices are remembered in the job and local preferences.

For a custom vLLM server, set its URL in Advanced settings. The app sends your saved server key
only to that origin: the same scheme, host and port. An imported project pointing to a different
origin needs its own authorization. Paths on the configured origin share the saved key.

Fresh self-hosted captioning uses
**RationallyPrime/CapQwen3.6-27B-BLIP3o-Long-Caption-Distilled-FP8-NVFP4** and offers GPUs with
at least **32 GB**. The measured launch recipe uses a 16,384-token context, four concurrent
requests and 90% GPU memory utilisation. Requests disable thinking for this distilled caption
model. Saved custom model choices, memory requirements and explicit request overrides remain
yours; changing providers does not carry an automatically derived CapQwen setting into that provider.
When a saved self-hosted project uses another model, Captioning shows the current default.
**Use current default** switches its model and saves the choice, preserving its server,
request settings and reviewer.

### Caption with your ChatGPT plan

Choose **Continue with ChatGPT** in Settings, read the access explanation and approve sign-in
in your browser. On Captioning, choose **OpenAI → ChatGPT plan**, then select a model from your
account's catalog. **Manage usage** opens [ChatGPT usage settings](https://chatgpt.com/settings/usage)
for your allowance and app limits. Choose a model with image support for photos and clip frame sheets.

The selected account handles every OpenAI request: captions, the optional reviewer, model
comparisons and photo/concept assistance. **OpenAI API credits** selects your separate API key.
You choose the billing route; the app keeps that choice. Your ChatGPT account supplies the
available models and allowance, with usage charged to the plan or credit balance you authorize.
Other providers use their own accounts.

**Caption clips with your ChatGPT plan.** The app sends each selected clip as a sheet of nine
numbered frames up to 24 seconds, or sixteen for longer clips, in time order with sample
timestamps. ChatGPT describes the observed motion
in your project's H3 video, LTX or other selected clip profile. The original clip, sample ID,
caption sidecar and response record stay together in the project.
The [clip comparison](CLIP-CAPTION-BENCHMARK.md) records the motion checks behind this default.

Frame sheets carry no audio. For H3 clips with sound, turn **Train audio** off to caption and
train their picture and motion; both caption audio fields use **N/A**. To train sound too, use
a captioner that can inspect it. A clip with no audio track can use N/A with either choice.

The ChatGPT route returns native structured captions or JSON. Leave output
token limits and sampling controls such as temperature unset: this API does not accept them.
Unsupported settings produce an error. Reaching a usage limit stops new requests and directs
you to **Manage usage**; completed captions stay saved.

Select an existing account to reuse it, **Sign in again** to renew authorization, or
**Continue with ChatGPT** to add another account or workspace. **Sign out** clears local tokens
and requests remote revocation. If remote revocation cannot be confirmed, disconnect the app
in ChatGPT settings. Your sign-in stays on this Mac; shared project files contain no account
tokens. The Python CLI uses its configured OpenAI API credentials.

See OpenAI's [sign-in flow](https://developers.openai.com/siwc/token-sharing-open-source/sign-in)
and [API limitations](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations)
for the service contract.

### Connect OpenRouter

Open **Accounts & settings → Connect OpenRouter** in a real project and approve access in
your browser. ConceptStudio saves the returned key in Keychain and sends caption requests
directly to OpenRouter. Cancelling leaves your previous key in place. Account status shows
the usage and allowance supplied by OpenRouter. See
[OpenRouter authorization](https://openrouter.ai/docs/guides/overview/auth/oauth).

### Prepare and train

Import from a folder, selected files, Apple Photos or a Hugging Face imagefolder dataset.
Folder imports include subfolders. Hub imports accept URLs, revisions and subfolders on
Images and in the new-project flow. **Exclude duplicates…** selects all but the highest-resolution
copy in each group; inspect the selection before applying it.

Choosing **Apple Photos…** on Images opens ConceptStudio's native album browser (`PHPhotoLibrary`),
showing non-empty Smart Albums (Recents, Favorites, Selfies, Videos, Screenshots), User Albums,
nested folders and shared albums, with `All`/`Photos`/`Videos` filters, batch selection and
optional on-device face matching (**Match `<trigger>` faces**) inside any album. Imported items
record their album provenance (`Apple Photos · <Album>`). Access uses the sandboxed
`com.apple.security.personal-information.photos-library` entitlement. macOS requires full Photos
library access (`.readWrite`) for browsing albums and previewing thumbnails. Face matching reads
thumbnails on your Mac. Import copies the selected photos and clips into the project. If access
was denied, the browser links to System Settings. Because macOS 15's public PhotoKit API does
not expose People & Pets albums, **Use system Photos picker (includes People search)** remains one
click away in the browser header and permission states whenever you want Apple's built-in People
search or Limited-access selection without granting full library access.
When Photos supplies HEIC or HEIF, Studio makes the same upright PNG as Finder import.
This avoids another round of JPEG compression and can take more disk space. Previous JPEG
copies stay in the project. Importing the HEIC again adds the PNG separately. Other unsupported
Photos formats still use JPEG. Finder also converts TIFF to PNG. Matching `.txt` captions and
`.json` response records travel with their images, including through format conversion and
filename changes. Captions imported from text show **Imported**; human-final records stay
protected. Use Captioning's bulk protection action before a rerun to keep imported captions.
Parquet-only Hub datasets require conversion to imagefolder before import.

Review dataset advice, duplicate candidates and **Include in training** before captioning.
Advice samples up to 48 evenly selected examples; the full included set remains available for
training. Excluded media stays in the project. **Undo curation** restores a selection or
approved edit during the current session.

Define a concept and choose **Confirm concept and continue** (⌘↩). Person and object/character
concepts require confirmed locators. Reference photos guide suggestions; person concepts need
references for model-assisted identity proposals. Manual mapping works without references.
With one detected face, checking a person concept fills the locator from its class noun;
describe the subject explicitly in multi-person scenes. Review model proposals before
confirming them. Accept one proposal or all eligible suggestions, with Undo. Style and motion
concepts apply to the whole target and skip Mapping.

Select multiple samples with ⌘-click or ⇧-click to confirm a shared concept and location or
clear their assignments. **Match faces on this Mac** uses SFace to compare faces with your references.
In a single-person project, **Confirm matches** confirms only single-face samples in the match
band and lists the rest for review. **Not sure** keeps a sample
unconfirmed, with an optional note and its own filter. Confirm-and-next moves forward and
skips marked samples. Exclude is a separate action. Right-click a sample in Images or Mapping
to use it as a reference photo.

Mapping defaults to numbered 3×3 contact sheets, with single images and 2×2 sheets available.
Each proposal includes a scene description for checking tile correspondence. Downscaled
images, concurrent vLLM requests and per-image transient retries speed up the run. Saved
proposals survive interruptions; confirmed samples are skipped. Progress shows a count and
estimated time remaining. See [the measured layout comparison](MAPPING-BENCHMARK.md).

SFace runs locally. First use downloads OpenCV Zoo's 39 MB Apache-licensed weights; credit and
the licence are shown beside the action. Scores fall into **Match**, **Needs review**, and
**No match**. Clips use five frames sampled across their duration. Consistent single-face
results receive Match or No match; disagreements, missing faces, multiple faces and unclear
landmarks stay in Needs review. Tilted faces, collapsed landmarks and photos with no detected
face go to review.
Concepts warns about small or blurry reference faces. Excluding a photo keeps its assignment;
it never records a confirmed absence. [Calibration and measured behaviour](MAPPING-BENCHMARK.md).

Use **Edit photo, crop, and colour** to drag the crop handles, rotate, straighten, or suggest a
crop around a chosen person. Apple's auto-enhance, exposure, highlight, shadow and white-balance
controls work on your Mac. The project keeps the original and editable settings. Applying an
edit replaces the training target and clears its caption and subject assignment for a fresh
review; style and motion assignments carry forward automatically. **Put back original**
restores the source, and **Undo curation** steps back through edits.

If another person cannot be cropped out, **Exclude photo** leaves it out of training.
**Mask other people out of training** draws loss-mask regions for AI Toolkit: cover the unwanted
person's body as well as their face. The trainer ignores loss in those regions while the
photo remains intact. Unsupported trainers explain the limit. Make crop and colour edits
before drawing the mask; changing the source pixels invalidates it.

**Bring outliers into line** measures the included photos' exposure and colour on your Mac.
Review each proposed correction and select the photos to change. Only those outliers receive
individual corrections; the rest of the dataset keeps its variation. Applying corrections
retains originals and resets the affected captions.

For video, set **Start time** and
**Duration**, preview the segment and choose its training model. **Advanced: Exact frames and
size** exposes frame indices, supported frame counts and dimension limits.

Video preparation follows the chosen model's requirements:

- **LTX:** 9–257 frames in steps of eight. Select a constant-frame-rate portion; variable
  timing cannot be retained by the current trainer.
- **H3:** 5–243 frames in steps of seventeen, at exactly 24 fps. Other rates, including
  23.976 fps, require conversion before approval.
- Approval preserves the selected timing and full scene, aligns dimensions for the trainer,
  and writes the MP4 used by both captioning and training. Inspect its frames or play it back.
  LTX derives its buckets from these targets; H3 groups clips by exact frame count and uses
  a resolution cap that retains the approved dimensions.
- Gemini accepts inline video and samples it at 24 fps. OpenRouter and vLLM accept video when
  the selected model supports it. OpenAI and Anthropic routes accept images only. The Python
  CLI supports Gemini/OpenRouter video; its pydantic-ai route does not support vLLM video.
- Encoded video requests must stay below 20 MiB, including prompts, schema and retry history.
  See the [CORE-SPEC route table](CORE-SPEC.md#video-route-contract-owner-decision-2026-10-11) for details.

Approving a segment selects the matching LTX or H3 caption format. Review or re-caption saved
text when changing formats; existing captions retain their text.

For H3 clips, **Train audio** on Captioning and Training chooses whether the model learns sound.
It starts on. Turn it off to train picture and motion alone, and use `N/A` for both caption
audio fields. The clips keep their audio tracks; the trainer excludes audio supervision.
The project remembers the choice, and each saved run shows and retains its own setting.

**Upscale and restore…** on Images enlarges and repairs images or clips with SeedVR2 on your
cloud GPU. Choose the media and model, then compare each returned result with its original
before keeping it. Pay particular attention to faces: restoration can invent detail.
**Put back original** restores the source even after reopening the project. The automatic
`v0.3.10-20261022` pod images include SeedVR2. See [pod images](../../pod/images/README.md)
for the installed models and services.

Cloud GPU stays at the bottom of the sidebar and is available from Welcome. Choose captioning
or training to filter offers by the relevant model. Rental and caption-server startup show
progress and wait for boot. Mapping, captioning and advice requests hold off the idle stop;
its interval accepts typed minutes.

Hosted captioning needs no GPU rental. For self-hosted captioning, turn on **Advanced user** in
Settings, choose **Rent or choose a
cloud GPU for captioning**, rent on Cloud GPU, then return and choose **Start caption server
and use this cloud GPU**. ConceptStudio starts the server and checks its authenticated vLLM
endpoint. The default caption model,
`RationallyPrime/CapQwen3.6-27B-BLIP3o-Long-Caption-Distilled-FP8-NVFP4`, fits a 32 GB GPU.
Complete captioning and dataset preparation before training on a single GPU.

ConceptStudio automatically chooses its pre-built, vetted GHCR container image
(`ghcr.io/rationallyprime/concept-captioner-pod-*`) for your selected trainer; custom training
container images are not supported. New GPUs use 300 GB of **Temporary** storage unless you choose
a network volume. Stopping the GPU deletes temporary files and ends storage billing with it, so each
finished checkpoint is published to Hugging Face or copied to the project's `results` folder while
training continues. A run that saves to this Mac needs the app open and the Mac awake for those
copies. A network volume keeps its files after a stop, can be reused by another GPU in the same data
center, and is billed until you delete it in RunPod. With one selected, the GPU list shows stock in
its data center. GPUs rented by older versions keep their own 300 GB disk: **Stop** keeps its files
and RunPod bills it until **Remove** deletes it.

The app checks which tools the running GPU image contains. Training, generation, captioning,
Upscale, reports and cleanup are offered only when their tools are installed. Missing tools
show the next step before any inputs are uploaded. Saved outputs remain downloadable; when
the image cannot publish a LoRA, the result is saved to your Mac.

Cloud GPU and Training list the prerequisites for training with links to the relevant steps.
Complete them before starting training; you can rent earlier when you need the GPU for
captioning. Keep a stopped GPU while renting another: **Stopped, kept** lists retained GPUs,
their contents and daily storage cost. Each GPU remembers whether it was rented for captioning
or training, including after reopening the project. Starting a kept GPU restores its purpose
and asks before stopping the current GPU.
Only one GPU runs at a time. Remove confirms deletion of the selected GPU's disk, and the app
blocks removal while its results remain unsettled or unsaved.

Turn on **Settings → Advanced user** for custom captioning servers and key-only SSH
(**Advanced: custom servers and cloud GPU**), caption model and batch controls, multiple concepts,
caption overrides and detailed training controls. Turning it off keeps your settings; each screen
lists active non-default choices. The training picker adds 18 AI Toolkit architectures with their
licences and upstream issue notes. **Unverified recipe** identifies settings drawn from the
trainer's defaults rather than a measured GPU run. ConceptStudio's vetted pod images share this
model table; see [models and recipes](../../docs/model-table.md).

When you choose **MiniMax H3** or **MiniMax H3 Image** for training, the picker shows that
model's notice and links its licence by name. Read the notice before your first training
rental for that model, or before training if you already have a GPU. An H3 reference build
and an H3 render rental each show the H3 notice before their first start. Switching a rented
production GPU to rendering shows the same render notice before its services change. You
can read the notice again in the reference build options, H3 rental sheet or H3 render model picker.

Set training length in the number field. For H3, Advanced controls checkpoint cadence,
retention, saved precision, resolution buckets and adapter selection. Automatic selects
Circlestone's adapter for still images and Ostris's v3 when clips are included. Circlestone's
adapter requires guidance preservation loss off. Ostris's adapter and adapter-free training
support that control. New H3 selections start with checkpoints every 300 steps, 40 retained,
float32 saves, 768/1024 resolution buckets and guidance loss off with target 3.5. Imported
recipes and repeated runs retain their saved settings. Generation guidance is a separate
control.

Choose hardware for the training model:

- **FLUX and LTX:** at least 32 GB GPU memory. LTX defaults use an 8-bit text encoder,
  quantized training, an 8-bit optimizer and tiled image preparation.
- **Qwen-Image-2.1:** at least 80 GB GPU memory for bf16 training without quantisation.
  Accept its Qwen Research License terms, including non-commercial use. The first model
  download is about 32.5 GB.
- **Krea 2 (Raw):** at least 96 GB GPU memory for bf16 training. Accept the Krea 2
  Community License access conditions on Hugging Face and connect that account. Training
  uses Raw weights; generated previews use Krea 2 Turbo at eight steps.
- **H3:** the BF16 recipe uses a 96 GB GPU reference. The app checks the connected GPU's memory
  before uploading inputs. Batch size and resolution still determine the run's memory use.
- Rentals request at least 60 GB host RAM per GPU for model loading.

See the [model table](../../docs/model-table.md) for recipes and hardware requirements,
and [APP-STATUS](APP-STATUS.md) for completed training runs.

**Regularisation images** preserves the base model's class knowledge while it learns your
concept. FLUX.1-dev, Z-Image, Qwen-Image-2.1 and H3 can draw their class sets; H3 draws a smaller
set of stills and reuses it. **Use my own regularisation images** in Advanced accepts a folder
and captions it with the project's captioner, using the class noun without the identity trigger.
The model table marks every row **Offered**, **Own images only**, or **Not possible**, with the
reason. The control appears with that explanation on trainers without native prior preservation.

**Training-time augmentation** is off by default. Person projects offer horizontal flips;
style projects can use all eight square symmetries on square, unmasked stills. Rectangular or
masked images retain horizontal flips, which stay aligned with the loss mask. Captions naming
**left** or **right** keep their original orientation. The trainer performs these transforms
while loading samples; the project creates no duplicate image files.

To start from an existing H3 LoRA, import its native AI Toolkit recipe on Training and select
its `.safetensors` weights. Both files are copied into the project. Review the imported
optimizer, precision, trained-layer settings and new training length, then start. This creates
a new run at step zero on the selected project's dataset, with fresh optimizer state and model
components downloaded at pinned revisions. Reopening the project before starting requires
selecting the recipe and weights again; the copied files remain. **Resume latest checkpoint**
continues an existing run and its state on the original storage instead.

Publish lists uncaptioned samples and leaves them out by default. **Include them anyway**
includes those samples without captions. Excluded and Not sure samples stay out. Hub
publication and direct GPU uploads use the same selection of saved captions.

Turn on **Adult content** on Concepts for an adult dataset. Person defaults describe dress or
undress in every project. Adult projects also describe sexual activity and other people
involved, with neutral guidance in the bundled skill. Captioning recommends a self-hosted
model. Turning the setting on makes the dataset and the trained model private. Either can be changed
afterwards, in Publish and Training. The
shared `adult_content` job setting applies identically in Swift and Python.

With Hugging Face connected, Publish sends the selected targets, saved sidecars, imagefolder metadata and
`concept-captioner/job.yaml` in one commit. Media names remain the shared sample IDs; reference
images stay local. **Private dataset** is on by default.

Without a Hugging Face connection, choose **Check training data** on Publish. **Start training** captures
saved inputs, uploads them through the pod agent and waits for installation before launching
the trainer. Limits are 2 GiB per file and 20 GiB per dataset. Editing is held only while the
snapshot is captured. Train directly from your Mac without a Hub dataset account. Gated base
models such as FLUX.1-dev require their own access credentials.

Set the rental's spending limit before creating the GPU and the separate run budget before
training. A new run starts a new spend total. Resume keeps the run's cap and adds continuation
cost. Raise the cap explicitly before resuming a run that reached it. The app tries to stop
the GPU at whichever cap it reaches first. Estimates cover GPU time. RunPod bills storage
separately. The rental controls and **Compute → Spend** carry the reminder from the terms.
Spending and idle limits are conveniences, and RunPod's console is the record of what is running.

**RunPod Serverless.** ConceptStudio requests a minimum of zero workers and a maximum of
one per endpoint, with a five-second idle timeout. Shutdown can take longer. Check RunPod
for the actual worker state.
[RunPod bills for worker startup, execution and the idle wait](https://docs.runpod.io/serverless/pricing).
GPU charges end when the worker stops. Container storage costs extra.
RunPod sets an endpoint's maximum to zero after 14 days without a request. ConceptStudio sets it
back to one before it sends the next job.

RefPack builds have a ten-minute execution timeout. A rebuild that reuses every encoded
input locally sends no job. A render, repair or finishing pass has a 15-minute execution
timeout. ConceptStudio checks the cost of one full execution against the render spending
limit before submission. That check and the execution estimate exclude startup, idle time
and storage. The total bill can exceed the displayed amount.

**Pod-side watchdog and Mac fallback.** Once a watchdog-capable cloud GPU's control agent first
answers (`/health` advertises `"watchdog": true`), ConceptStudio asks the pod to arm its own spending-cap
and idle watchdog. It sends changes to the settings when raising the pod or run budget
(tightening the active cap to the lower of the two), updating the idle limit (`1–10080` minutes),
toggling **Keep this cloud GPU running while idle**, starting or finishing app-managed work, and
tracking output custody.

Lowering the rental cap with `podctl watchdog arm` takes effect on the pod immediately. At its
next check the Mac saves that lower cap for this rental, including after reopening the project.
Completing a training run releases its own limit. Raising the rental cap in ConceptStudio
requires confirming the new amount. Older agents that cannot distinguish these two limits
rely on the Mac to check the limits.

- **Pod-scoped stop key preferred, with Secure Cloud vetted-image fallback:** When a pod starts
  with a pod-scoped `RUNPOD_API_KEY` in its environment (`podagent` captures it into process memory
  at startup, strips it from all child processes, and reports `"watchdog_pod_key": true`),
  ConceptStudio arms `/watchdog` without sending your Mac's account key. Otherwise, ConceptStudio
  transmits your RunPod API key to `PUT /watchdog` **only** after verifying live with RunPod that
  the pod belongs to your active key, runs on **Secure Cloud**, and uses a vetted
  `ghcr.io/rationallyprime/concept-captioner-pod-*` image (kept strictly in agent memory, never
  baked into pod creation env, never sent across HTTP redirects, and omitted on live updates).
- **Offline stops and saved files.** When the pod confirms its rate, cap and idle settings,
  it can request a stop at the spending limit even if your Mac sleeps or ConceptStudio closes.
  With idle stop enabled, it can also request a stop after training finishes and the idle limit
  is reached. A GPU on temporary storage loses its files at that stop: while the app is closed, only
  checkpoints already published to Hugging Face or copied to the Mac survive. Files on a network
  volume, or on an older rental's own disk, stay and RunPod continues to bill for them.
- **Community Cloud GPUs**, unknown-cloud pods and pods using an unverified image never receive
  your account's RunPod API key from ConceptStudio. The watchdog can stop local GPU services
  without that key. On Community Cloud the automatic stop only works while ConceptStudio is
  open and online. Older images without `/watchdog` also rely on the Mac to request a stop.
- **Keep ConceptStudio open on an awake Mac** for the app to check your spending and idle
  limits. Check RunPod's console before you walk away from a long job.

The idle clock starts when the cloud GPU's control agent first answers; image downloads and boot
time do not consume it. Until then, the GPU shows **Starting**. GPU spending counts from the
start of the rental, including boot.
**Keep this cloud GPU running while idle** and pending outputs postpone idle checks only.
When the spending guard triggers, it rejects new service starts (`409 watchdog_triggered`)
and retries unconfirmed stop requests with bounded backoff. While ConceptStudio is open,
unsaved results and app-managed work such as dataset publishing hold off the **idle** stop
and restart the countdown when finished. **Stop everything** cancels local work, waits for it to settle and stops the GPU.
During training on temporary storage it first saves the newest finished checkpoint. If that fails, it
says what would be lost and asks whether to stop anyway. Spending limits never wait for a copy.
The Close and Quit warning offers Stop as the default choice and shows whether the pod
has confirmed its settings or needs the app open. An unconfirmed stop keeps the project open.
A saved running GPU's cost and Stop controls appear on Welcome after relaunch, even before a
project is opened.

If the Mac was offline when RunPod stopped the GPU, the spending screen shows a range. Its upper
estimate counts against the existing limit. Posted hourly GPU charges can narrow the range.
To restart, choose a limit above the upper estimate or confirm a specific additional allowance.

Stopping clears temporary storage. A GPU that used it has nothing to restart, so renting another
removes it. A network volume or an older rental's own disk keeps its files and its storage bill, and
that stopped GPU can stay in the kept list while you rent another. Recovering an existing GPU also recovers its unsaved-output warning. Check your own
copy before acknowledging it. Removing the GPU permanently deletes its disk. Network volumes survive removal. See
[RunPod's storage rules](https://docs.runpod.io/pods/storage/types).

Caption drafts follow you between samples and screens. **Save caption** or Command-S on
Review writes the selected draft; **Discard edits** restores the saved text. Closing,
quitting or switching projects asks before discarding drafts. Dataset preparation uses saved
captions, so save edits before publishing or training.

Use **Clean completed dataset copies** on Cloud GPU to reclaim eligible dataset storage.
The same cleanup runs at training and generation start. It preserves current, active, failed,
unknown and shared inputs, plus the latest three resumable completed runs. Checkpoints,
generated results and model caches stay on storage.

### Try a trained result and reuse a run

Before training, review the project's **Post-training report** prompts. The app selects
category-specific subjects, clothing, poses and settings absent from the saved captions.
Identity reports also render the same scenes without the trigger to measure identity bleed.
Adult-content projects require your own prompts. The report's rendering and judging share the
training run's budget; the Training screen shows the work before you start.

The first run freezes the prompt set, seeds, render settings, judge model and reference images
into a comparison group. Editing a used prompt set starts a new group. After training, the app
saves the checkpoint, renders matched base/LoRA outputs, and scores the results. Identity and
bleed use local SFace cosine similarity; style uses VGG19 Gram-feature cosine similarity; the
GPU captioner judges prompt adherence. These scores have distinct meanings and are shown
separately, with scored-sample counts. A missing face or failed judge remains a missing score.

The report compares runs within the same group side by side, down to each prompt and seed.
Completed renders stay in the project if a later scoring step fails. **Continue report**
finishes the remaining work when its GPU and checkpoint are available. Models without a
generation route explain that limit on Training.

Open **Monitor → Generated results** to compare the base model with your trained LoRA on the
FLUX.1-dev, Z-Image, Qwen-Image-2.1, LTX-2.3/2.5, H3 and Krea 2 routes. Select a checkpoint,
enter prompts and seeds, then generate.
Both sides receive identical inputs with the LoRA as the changed variable. H3 generates still
images or video, including from a LoRA trained on still images. Complete comparisons are saved
in the project gallery. Failed comparisons retain any downloaded files for inspection and
show the failure; unsupported model/trainer combinations explain the requirement.
**Save trained model to this Mac** downloads the model files.

Set **Save trained model to** on Training for the current project. With a Hub account, an empty
destination starts as `<account>/<project>-lora`; edit it to choose another repository.
Without a Hugging Face connection, the result goes to the project's results folder. Each run retains its
original destination and privacy, including when you retrieve or publish it later.

Browser sign-in renews access on the Mac when Hugging Face provides a refresh token. Dataset
requests and cloud model starts obtain a current access token. The refresh credential stays on
the Mac. For browser-connected training on Secure Cloud, the app publishes the completed LoRA with a fresh
credential; if the app is closed at completion, publication waits until it reconnects. The
trained files remain on the cloud GPU's storage, and a failed publication retains the existing
verified-download recovery path. A sign-in that cannot renew asks you to reconnect.

Open **Saved runs** for dataset revisions, training settings, checkpoints, outputs and cost
records. **Load settings for repeat** copies a run into Training and starts with its recorded
dataset revision. Edit the settings, or choose **Use this project's current dataset instead**
to refresh its data revision, caption format, triggers and video status while keeping your
training edits.

Use **Resume latest checkpoint** with a trainer and checkpoint that support resuming. Keep
the original storage and set a total step count above the checkpoint step. Pruned Hub inputs
are restored from the pinned revision. Direct-upload runs require their original media,
saved captions and job settings; use Repeat to train changed inputs as a new run.
GPU cost records cover compute; storage is billed separately.

## Inspect and export a saved cut in Terminal

The installed app runs in a sandbox. Open the exact project in Studio once to grant folder access, then close the project. Use a destination under that folder, for example `mkdir -p "$PROJECT/Exports"` and `--out "$PROJECT/Exports"`. The command reuses the matching Recent Projects permission for the duration of the operation.

Save the edit and close the project in Studio. From the repository root, set
`PROJECT` to the production folder containing `production.json`. The first
command lists scene IDs, shots, chosen takes and every placement in order.
Use the scene ID, including its original capitalisation, for the export.

```bash
PROJECT="$HOME/Movies/My Production"
swift run --package-path app ConceptStudio production inspect "$PROJECT"
printf 'Scene ID from the inspection  '
read -r SCENE_ID
swift run --package-path app ConceptStudio production export "$PROJECT" --scene "$SCENE_ID" --out "$HOME/Movies" --codec h264
```

Each shot lists its readable `takes` once, including failed and unselected attempts.
Repeating a placement does not repeat a take. Check `unreadableTakes` for damaged
receipts. Each take shows its state, currency and cost basis. An absent
`estimatedCost` means the amount is unknown. RunPod delay and execution appear
separately as `serverlessDelayMS` and `serverlessExecutionMS` when recorded.
Serverless execution estimates exclude startup and idle charges. This covers
shot takes only. Separately billed finishing, training and asset jobs have
their own records.

Frame numbers start at zero and the out frame is excluded. The command
uses the saved loudness target, trims and current finishes. Missing or
unreadable media appears as an issue in the JSON and prevents export.
The output folder must already exist. Omit `--codec h264` for ProRes 422.
The command prints the new movie path. Add `--subtitles` to write the spoken
lines beside the movie as an `.srt` file with the same name; its path is the
second line printed. The command stops if nobody speaks in the cut. Errors go to standard error with a
nonzero exit status. Neither command opens the studio window, requests a
render, or changes a selection.

Each placement reports two pairs of frames. `inFrame` and `outFrameExclusive`
count the chosen take's own frames. `timelineStartFrame` and
`timelineEndFrameExclusive` count the cut's 24 fps frames. `takeID` is the take
the placement plays, and `sourceFrameCount` is that take's length. A take has
one choice per shot, so two placements of a shot always play the same take.

Each scene also has a `revision` that names its saved cut. Pass it back as
`--revision` to `choose`, `trim` or `export`. The command then stops if the cut
has changed since you inspected it, for example in Studio.

### Render costs in Terminal

```bash
swift run --package-path app ConceptStudio production spend "$PROJECT"
```

This prints the Render costs report from Studio as JSON: one line per render
attempt, repair or finish, with `estimatedCost`, `state` and whether it is the
chosen take. `knownEstimate` is the sum of the amounts that are known.
`perChosenTake` is absent while any amount is unknown. One job is one line,
however often its take is placed and even if it was recorded twice. The amounts
are estimates from execution time or observed rental spend. Startup, idle and
storage costs are excluded; check the provider for confirmed charges. The report
is read from the receipts in the project. An attempt that is still waiting in
Studio's Compute queue and has no receipt yet is not listed.

In `production inspect`, a take that ran on a dedicated rental also shows what
was approved for it: `approvedHourlyRate`, `appliedJobCap` and
`authorizedCeiling`. They are absent when none was recorded.

### Choose a take and trim a placement in Terminal

These two commands change the saved cut. They use the same checks and the same
save as the Take review and Edit screens. Neither renders a take or spends
anything. If Studio has the project open, its window reloads the cut.

```bash
swift run --package-path app ConceptStudio production choose "$PROJECT" --scene "$SCENE_ID" --shot "$SHOT_ID" --take "$TAKE_ID"
swift run --package-path app ConceptStudio production trim "$PROJECT" --scene "$SCENE_ID" --placement "$PLACEMENT_ID" --in-frame 12 --out-frame-exclusive 48
```

`choose` selects a delivered take from the shot's `takes`. Every placement of
that shot then plays it. Existing trims move to the same moment in the new
take. When that applies, the command lists the placements and stops, as Studio
asks before replacing a take. Repeat it with `--accept-moved-trims` to go ahead.

`trim` sets which source frames one placement plays, by placement ID. Frames
count from zero and the out frame is excluded, as in the inspection. Studio's
trim fields show the last frame included, so 12 to 47 there is 12 and 48 here.
A placement whose movie is missing cannot be trimmed.

Both print the scene as it is after the change, with `saved`, the
`previousRevision` and, for `choose`, `movedTrims`. Add `--dry-run` to see the
result without saving. Changing a take or a trim leaves an existing finish out
of date; the placement's `finish` says so, and export then uses the source take.

### Look up the screenplay in Terminal

`script` reads the [Fountain](https://fountain.io) file in the project's `Screenplay` folder with the links
confirmed in Studio. It changes neither and contacts nothing.

```bash
swift run --package-path app ConceptStudio production script "$PROJECT"
swift run --package-path app ConceptStudio production script "$PROJECT" --find "KNOCK"
swift run --package-path app ConceptStudio production script "$PROJECT" --scene "$SCENE_ID" --shot "$SHOT_ID"
```

On its own it lists the scene headings, each with how many of its actions, sounds and spoken lines are in the cut,
planned or without a shot. `--find` returns every place the words appear, `--passage` one passage,
`--heading` everything under one heading, `--scene` the passages linked to a scene of the film, and `--all` the
whole script. `--nearby N` sets how many neighbouring passages to include. Each passage has its text, kind,
speaker, heading, line in the file and links. A link gives the shot, its chosen take and every placement with
source and timeline frames, as `inspect` does. `voice` names the character the
director chose for a speaker, their approved performance and whether it says this line. `coverage` is one of these,
and is absent when nothing is linked:

| `coverage` | Meaning |
| --- | --- |
| `in_cut` | A linked shot plays in the cut |
| `no_movie` | It has a placement without a take to play |
| `not_in_cut` | The shot is linked but has no placement |
| `scene_only` | Only a scene is linked, to the passage or its heading |
| `missing` | The linked scene or shot is gone or can't be read |

A passage ID contains the start of the file's `revision` and stops working when the file changes. A link made in
an earlier version follows its passage while there is only one it can be; `linksKeptThroughRewrite` counts those.
The others are in `linksToReview` and point nowhere until the director settles them in Studio. Their `reason` is
`changed`, `unclear` or `gone`, and `candidates` lists the passages they could be now. Links are saved in
`screenplay.json` beside `production.json`, with the text of each script version they were confirmed in.

### Connect an AI app

`ConceptStudio mcp` serves the same operations to an AI app over the
[Model Context Protocol](https://modelcontextprotocol.io) on standard input and
output. The AI app starts it. It answers the 2026-07-28 protocol and the older
versions that begin with `initialize`.

| Tool | What it does |
| --- | --- |
| `list_films` | The productions in Recent projects that can be opened |
| `inspect_film`, `inspect_scene` | Scenes, then one scene's shots, takes and cut |
| `view_take` | Up to eight still frames from a take |
| `render_costs` | The same report as `production spend` |
| `read_screenplay` | The same answers as `production script` |
| `choose_take`, `trim_placement` | The same change as `choose` and `trim`, with a required revision |
| `export_movie` | A scene or the whole film into the project's `Exports` folder |

It reaches only productions opened in Studio, names them by an ID instead of a
path, and has no tool that renders or spends. The frames, names and script it
returns go to the company behind the AI app.

The installed app adds itself to Claude from Accounts & settings. For another
app, or a development build, add a local STDIO server with the app's executable
as the command and `mcp` as its argument. The file Claude installs is made from
[`app/Connector`](../Connector) by `scripts/build-app.sh`.

## Building and distribution

Build your own copy from the repository root with Xcode installed:

```sh
scripts/build-app.sh debug
# app/dist/ConceptStudio.app
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' scripts/build-app.sh release
# signed and notarised, with a notarytool keychain profile stored once:
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
  CONCEPTSTUDIO_NOTARY_PROFILE=<profile> scripts/build-app.sh release
# then the shareable disk image (same two variables): app/dist/ConceptStudio-<version>-<date>.dmg
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
  CONCEPTSTUDIO_NOTARY_PROFILE=<profile> scripts/build-dmg.sh
```

Release builds use the UTC build time as `yyyymmddHHMM` for the build number. A locked counter in
`app/dist/.last-release-build` also handles two builds in one minute or a clock adjustment.
Keep that file when moving release work to a Mac whose clock might be behind the previous
build. `CFBundleShortVersionString` continues to come from `Version.txt`.

The build copies the executable and resources into `app/dist/ConceptStudio.app`. It compiles
`app/Packaging/ConceptStudio.icon` with `xcrun actool`, so Xcode is required in addition to the
command-line tools.

### Cut a beta release with updates

Use the release Mac and the same Developer ID identity as the previous release. From the
repository root, resolve the pinned SwiftPM dependency to get Sparkle's signing tools.

```sh
(cd app && swift package --traits SparkleUpdates resolve)
tools=app/.build/artifacts/sparkle/Sparkle/bin
```

**Once, with the owner present**, run the following on that Mac. The first command creates
the Ed25519 update key in the login Keychain under the ConceptStudio account. The second
exports its private half to the owner's chosen secure backup location. Keep the private
backup outside the checkout and release assets. On a replacement release Mac, the owner
can restore it with `generate_keys --account is.conceptstudio.app -f "$private_backup"`.
See [Sparkle's key setup and recovery instructions](https://sparkle-project.org/documentation/#eddsa-ed25519-signatures).

```sh
"$tools/generate_keys" --account is.conceptstudio.app
# Set private_backup to the owner's secure backup file first.
(umask 077 && "$tools/generate_keys" --account is.conceptstudio.app -x "${private_backup:?set private_backup}")
```

For each release, set the existing signing identity and notary profile, then build the app
and the first-install disk image. The public key lookup below reads the same account used
by the publishing script. The feed URL is the stable **Latest** asset in this repository.

```sh
export CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export CONCEPTSTUDIO_NOTARY_PROFILE='your-notary-profile'
export CONCEPTSTUDIO_UPDATE_FEED_URL='https://github.com/RationallyPrime/concept-studio/releases/latest/download/appcast.xml'
export CONCEPTSTUDIO_UPDATE_PUBLIC_KEY="$("$tools/generate_keys" --account is.conceptstudio.app -p)"
scripts/build-app.sh release --with-sparkle
scripts/build-dmg.sh
```

Write short HTML release notes for the build. Use a unique GitHub release tag for each
update, including rebuilds of the same marketing version. Set `tag` to that tag and
`notes` to the HTML file, then prepare the assets in a new directory. Keep the matching
app and dSYM in your release archive. The tag identifies the release URLs; preparation
can run before the tag or release exists.

```sh
prepared="app/dist/${tag:?set tag}"
scripts/publish-release.sh prepare app/dist/ConceptStudio.app "${notes:?set notes}" "$tag" "$prepared"
```

Inspect `appcast.xml`, `ConceptStudio.zip` and `ConceptStudio.html`. The appcast contains
the archive's EdDSA signature, byte length and bundle version. It also embeds the HTML
notes so the update window can display them directly. The download URL points to this
specific release tag.
[Sparkle's publishing guide](https://sparkle-project.org/documentation/publishing/)

**When ready to publish**, create a draft GitHub Release in `RationallyPrime/concept-studio`
for that tag. Attach the notarised disk image for first installs. Run the upload command
below to attach the three prepared update assets. Then publish the draft as **Latest**.
GitHub's latest-download URL requires a publicly accessible full release, even for this beta.

```sh
scripts/publish-release.sh upload "$tag" "$prepared"
```

To exercise packaging on a development Mac, run the following from the repository root.
The bundle checks sign temporary copies ad hoc. The publishing tests use temporary key
files and local fixtures, and also run in CI.

```sh
scripts/tests/test-build-app.sh
python3 -m unittest discover -s scripts/tests -p test_publish_release.py -v
```

### Illustrated Help in release builds

Use a logged-in Mac desktop session with FFmpeg, uv, GitHub CLI and Pandoc
(`mise install pandoc@3.14`). Allow the build session to capture its preview
windows. The sample project uses isolated accounts and needs no paid services.
Ordinary debug builds skip capture.

Edit [the manual](manual/Manual.md) before the build. Use bold for controls in
the walkthrough, italics for sample names and backticks for keystrokes.
`python3 scripts/manual.py` checks bold labels against the app’s English Swift
strings, including each part of a path separated by →. A label that still
exists on a different screen needs visual review.

Both release variants run the staged executable’s `production inspect` on
City Lights. SwiftPM’s preview host renders the native screens from the same
checkout. The guide includes a ZIP of the inspected project, before the preview host links its test adapter library. Pandoc builds the illustrated guide before signing. In the release
app choose Help → ConceptStudio Help → User manual.

Before publishing, open `app/dist/manual-comparison.html`. Compare new,
changed and removed figures with the instructions. A clock can change without
a UI change. The comparison reads the latest GitHub release. To use a local
copy instead, set `CONCEPTSTUDIO_PREVIOUS_APP` to the absolute path of its app
bundle. A release without figures has no comparison baseline. After any
correction, rebuild before making the disk image or update archive.

### Build with or without beta reporting

The commands above work without either telemetry variable. To explicitly build with
reporting disabled even when your shell has a configuration, use the following command.
The existing release-signing requirements still apply.

```sh
env -u CONCEPTSTUDIO_TELEMETRY_ENDPOINT -u CONCEPTSTUDIO_TELEMETRY_TOKEN scripts/build-app.sh release
```

For a reporting-enabled release, set `CONCEPTSTUDIO_TELEMETRY_ENDPOINT` to
`https://logfire-us.pydantic.dev` and inject `CONCEPTSTUDIO_TELEMETRY_TOKEN` from the
build machine's secret store. Then run `scripts/build-app.sh release`. The script embeds
the pair before signing. The token is a project write credential and can be extracted
from a distributed app. The destination project and token still need to be supplied by
the owner. A missing half of the pair disables sending. The sender accepts only the US base URL above.

A SwiftPM debug run can read the same two variables from its environment. A bundled
debug build can also use the pair embedded by the script. To run an unconfigured
SwiftPM debug copy, from `app/` use
`env -u CONCEPTSTUDIO_TELEMETRY_ENDPOINT -u CONCEPTSTUDIO_TELEMETRY_TOKEN swift run ConceptStudio`.
The user’s own **Logfire diagnostics token** in Advanced settings configures the pod only.

Archive `app/dist/ConceptStudio.app.dSYM` beside the matching release app. To read a crash
or hang report, copy one complete JSON request body from **Show what was sent** into a file,
or the `call_stack_tree` value of the record in Logfire.
On a Mac with Xcode command-line tools run the following command.

```sh
scripts/symbolicate-stack.py app/dist/ConceptStudio.app.dSYM report.json
```

The script matches binary UUIDs and resolves image-relative offsets using the matching
architecture’s symbols. Frames from images outside that dSYM keep their UUID and offset.

### Signing and distribution

Debug builds use an available **Apple Development** identity automatically, or the identity
you supply. Without a signing identity they are unsigned and run without the sandbox.
Release builds require the named **Developer ID Application** identity in Keychain and apply
the sandbox entitlements, hardened runtime and timestamp before verifying the signature.

Store notarisation credentials once with `xcrun notarytool store-credentials <profile>` and
set `CONCEPTSTUDIO_NOTARY_PROFILE` for release distribution. The script submits the app to
Apple, waits, staples the ticket and checks it with `spctl`. Use the same signing identity
across builds to preserve a stable app identity; changing it can require new Keychain and
folder-access approvals. Building does not launch the app.

`build-dmg.sh` requires a notarised Developer ID app. It creates
`app/dist/ConceptStudio-<version>-<date>.dmg` with the app, an Applications link and the app's
volume icon, then signs, notarises and staples the image. The
[signed release and completed workflow](APP-STATUS.md#end-to-end-run-through-the-app-2026-10-14)
are recorded in APP-STATUS.

Run `swift test` and `swiftlint lint --strict` from `app/`.
`swiftformat Sources Tests --lint` checks formatting. The native UI conventions are in
[DESIGN.md](../DESIGN.md).

The render script builds a snapshot of the sources against the local dependency checkouts, so it
needs Sparkle, Yams and onnxruntime under `app/.build/checkouts`. Sparkle sits behind a package
trait, so a normal build does not fetch it. From the repository root, fetch the checkouts once
(this is the only network use), then render the app's screens:

```sh
swift package --package-path app resolve --enable-all-traits
scripts/render-app-preview.sh [output-folder]
# Offscreen PNGs and source/render manifests in app/dist/visual-check by default
```

`resolve` can rewrite `app/Package.resolved`; do not commit that change. The snapshot build takes
several minutes.

The render pass captures minimum and default window sizes in light and dark appearances,
using the offline demo and isolated preferences. It leaves the desktop untouched. Use the
running app to check keyboard navigation, VoiceOver, titlebars and native vibrancy. Ordinary
`swift test` skips this render pass.

`app/ConceptStudio.entitlements` declares the sandbox (`com.apple.security.app-sandbox`),
user-selected read/write access, security-scoped bookmarks, Photos library access
(`com.apple.security.personal-information.photos-library`) and network client/server access. The
bundle includes its `NSPhotoLibraryUsageDescription` usage string. Sign-in callbacks listen on
`127.0.0.1` and close on completion, cancellation or timeout. Follow
[Apple's distribution signing procedure](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/)
when preparing a release.
