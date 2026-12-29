# ConceptStudio production build plan

> **Build plan, December 2026.** The phases below are largely what the app now does. Current behaviour is the [user manual](manual/Manual.md). Owner decisions remain in [ADR-0006](../../docs/ADR-LOG.md). This file stays the proposal, including names that were not adopted. Source references describe checkout `fffbd1a`.

## Summary

Start a scene, pick the project whose cast and locations it uses, and plan its first shot.
Render several takes, compare the same moment in each, and mark the one to use.
Edit the chosen takes into a scene and export it on the Mac. A later render leaves the cut alone.
Train an adapter through the familiar nine steps and use its result in any project.
One Compute view shows what the rented GPU is doing, what it costs, and how to stop it.

The product decisions are in `app/docs/PRODUCTION-DESIGN.md:32–68` and
`app/docs/PRODUCTION-DESIGN.md:86–92`. ADR-0001 governs dataset files and ADR-0003
governs spending (`docs/ADR-LOG.md:35–44`, `docs/ADR-LOG.md:111–120`).
**Proposal** applies throughout to file names, record fields, implementation choices,
migration, shortcuts beyond the brief, and the order of delivery. Each phase ends with
something a person can do. The three owner decisions are recorded at the end.

Source references are relative to `app/Sources/ConceptStudio/` unless they begin with
`app/`, `pod/`, or `docs/`. References describe checkout `fffbd1a` and the supplied
design brief. Proposed file names have no line numbers.

## Starting points that affect the build

| Area | What to carry forward |
| --- | --- |
| Shell | One main studio window owns a session. Settings and Help have their own scenes. The workspace enum has training, references, shots and cockpit. The sidebar builds its Production links separately from the training groups. The screen switch and footer are the places to change navigation. `ConceptStudioApp.swift:18–34`, `ConceptStudioApp.swift:72–80`, `Shots/Model/StudioWorkspace.swift:1–3`, `StudioRootView.swift:70–100`, `StudioRootView.swift:149–174`, `StudioRootView.swift:293–342`, `StudioRootView.swift:344–373`. |
| Training titles | Step seven is displayed as **Cloud GPU**. “GPU pods” in the production decision refers to this step. Keep the displayed names in order: Images, Concepts, Mapping, Captioning, Review, Publish, Cloud GPU, Training, Monitor. Empty datasets expose a subset, and Mapping depends on whether the concept needs a locator. Keep those rules and each step's original shortcut number. `StudioProject.swift:4–22`, `ConceptStudioApp.swift:90–93`, `ConceptStudioApp.swift:119–135`, `app/docs/APP-BRIEF.md:46–58`, `app/docs/PRODUCTION-DESIGN.md:88`. |
| Folder access | Create/open and recent-bookmark restore check for a dataset job. Opening constructs a training project and loads its media. The session also loads a Shots store and binds its plate folder to that dataset. The offline demo creates a temporary dataset and can supply a sample blocking document. `ProjectAccess.swift:38–48`, `ProjectAccess.swift:137–178`, `StudioProject.swift:179–213`, `StudioSessionProjectLifecycle.swift:128–159`, `StudioSessionShots.swift:16–27`, `DemoProject.swift:11–32`. |
| Shot planning | A Shots document already holds multiple scenes. Each has shared blocking, actors, plates and shots. The shot holds camera, guide indices, notes, compiled prompt and reference slugs. A blocking take describes actors' movements. A shot result is a small reserved destination record. Neither represents a rendered movie with its settings. `app/PrevisCore/Sources/PrevisCore/Document.swift:12–31`, `app/PrevisCore/Sources/PrevisCore/Document.swift:141–150`, `app/PrevisCore/Sources/PrevisCore/Document.swift:212–246`, `app/PrevisCore/Sources/PrevisCore/Document.swift:405–438`. |
| Shot to render | The exporter resolves the selected shot, plate and reference catalog. The prompt compiler derives facts from the scene and can compile its prompt. The Cockpit submit path takes its own inputs, stage, branch switches and overrides. P3 must connect these entry points. `app/Sources/ShotsMedia/ShotExporter.swift:16–59`, `app/Sources/ShotsMedia/ShotPromptCompiler.swift:200–204`, `app/Sources/ShotsMedia/ShotPromptCompiler.swift:338–372`, `H3CockpitRun.swift:170–207`. |
| Render history | Cockpit has one current receipt, written before POST and updated at completion. It can recover the prompt ID and download several outputs. Controls are separate mutable project settings. A project may also have an installed preset.json. The receipt carries neither the graph nor the seed and full settings. Extra files use a numbered suffix. `H3CockpitRun.swift:5–16`, `H3CockpitRun.swift:128–138`, `H3CockpitRun.swift:146–155`, `H3CockpitRun.swift:182–221`, `H3CockpitRun.swift:329–362`, `H3CockpitRun.swift:488–509`. |
| A working receipt pattern | Comparison generation sends explicit prompts, seeds and parameters. The pod writes the request, model revision, source config and output pairs to comparison.json. Swift retrieves the manifest from the run folder. Use this separation of request and result for takes. `GPU/GPUWorkspace+Generation.swift:60–69`, `GPU/GPUWorkspace+Generation.swift:137–166`, `pod/scripts/generate_results.py:711–738`. |
| Rental ownership | Training retains active and stopped-pod records. Cockpit persists a separate rental. The session supplies Cockpit with the training transport and initial limit settings. Welcome can display its retained rental. Joint stop and close controls sit above these independent lifecycles. `GPU/GPUWorkspace.swift:263–264`, `GPU/GPUWorkspace+KeptPods.swift:5–26`, `CockpitPodRental.swift:8–13`, `StudioSessionProjectLifecycle.swift:296–312`, `WelcomeView.swift:16–39`, `GPU/GPUJourneyView.swift:461–495`, `AppLifetime.swift:273–299`. |
| Jobs | The training agent starts named services with GPU allocations and parameters. ComfyUI has its own pending/running prompt queue and history. The current callers start services or submit prompts directly. Compute needs one list that orders work across both. `pod/docs/POD-SPEC.md:236–266`, `pod/docs/POD-SPEC.md:296–307`, `GPU/GPUWorkspace+ReferenceAssets.swift:103–117`, `GPU/GPUWorkspace+Upscale.swift:85–110`, `CockpitComfyClient.swift:51–98`. |
| UI and tests | Use the Instant Print tokens, chips, prints and figures. Use StudioSection for settings. MediaViewer provides a single-item viewing surface. NumberedContactSheet produces a JPEG for numbered tiles. The interactive takes grid needs native selection. Swift Testing examples exercise real folders and interrupted renders. TestSupport supplies temporary folders and sessions. The Cockpit URLProtocol stub lives with the client tests. `InstantPrint.swift:5–44`, `InstantPrint.swift:71–87`, `InstantPrint.swift:113–159`, `InstantPrint.swift:203–232`, `StudioStyle.swift:18–48`, `MediaViewer.swift:88–110`, `NumberedContactSheet.swift:6–14`, `app/Tests/ConceptStudioTests/TestSupport.swift:29–56`, `app/Tests/ConceptStudioTests/H3CockpitRunTests.swift:8–24`, `app/Tests/ConceptStudioTests/CockpitComfyClientTests.swift:7–20`. |

## Target model and disk layout

### Production project

A production project is a user-selected folder. A scene belongs to exactly one project.
All its scenes resolve the same Cast & World. A scene owns its blocking, shot plans and edit.
A shot owns its render attempts. Each file below has one writer and one purpose.

```text
<production project>/
  production.json                         project identity, title, Cast & World entries
  .conceptstudio/reference-assets/         existing build, receipt, preview and source layout
  Cast & World/<asset-id>/pictures/        original and approved pictures before a build
  Shots/Plates/                            location plates used by blocking
  scenes/<scene-id>/
    shots.json                             one-scene PrevisCore ShotsDocument
    scene.json                             edit placements and chosen take per shot
    shots/<shot-id>/
      plan.json                            render routes, preset and draft controls
      takes/<take-id>/
        take.json                          submit, execution, cost and delivery receipt
        submitted.json                     exact ComfyUI POST body
        outputs/                           movies, audio, pictures and reports from this execution
  inputs/<digest>/<filename>               exact render inputs retained for replay
```

Only create files when they have content. P1 can create a project with production.json
alone. Creating a scene writes its initial planning and edit files in a staging folder,
then renames the folder into scenes. Enumerate committed scene folders. Renaming a project,
scene or shot changes its display name, never the IDs used in links, queue entries or receipts.

Keep the current reference build layout and plate resolver usable in both folder kinds.
The reference root includes sources, audio and bundles, with versioned builds under slugs.
The plate resolver accepts a plain filename beneath Shots/Plates.
`app/Sources/ShotsMedia/ReferenceAssetPaths.swift:3–15`, `ProjectReferenceLibrary.swift:73–104`,
`ProjectReferenceLibrary.swift:398–417`, `app/Sources/ShotsMedia/PlateComposite.swift:17–31`.

### Adapter library

```text
<sandbox Application Support>/ConceptStudio/
  adapters.json                            durable library entries and folder bookmarks
  compute.json                             one active lease, retained disks, jobs and spend
<user-chosen adapter folder>/              one entry in the cross-project library
  job.yaml
  images/                                  media, <stem>.txt captions, <stem>.json response records
  skill/<name>/                            when a custom skill was selected
  results/<run-id>/                        retrieved LoRA checkpoints, training outputs and reports
  .conceptstudio/project.json              dataset-specific state
  .conceptstudio/training.json             training runs, choices and delivery records
  ...                                      existing optional dataset and legacy workspace files
```

The bottom tree is the existing contract. Preserve optional files and custom skill references
exactly. Keep retrieval and private publication as first-class destinations.
`StudioProject.swift:167–195`, `StudioProject.swift:276–280`, `StudioProject.swift:377–397`,
`app/Sources/ConceptCore/Sources/SidecarSink.swift:1`, `GPU/ProjectTrainingRecord.swift:3–14`,
`GPU/ProjectTrainingRecord.swift:35–55`, `GPU/GPUWorkspace+Results.swift:60–77`,
`docs/ADR-LOG.md:39–44`, `app/docs/APP-BRIEF.md:101–106`.

**Library entry.** Store an opaque adapter ID, security-scoped folder bookmark and last
displayed folder name. Remember its last journey step for resume. Read concepts, triggers,
run IDs, delivery state and available weights from the resolved folder. A link from an asset
selects the adapter ID and, when used for rendering, a specific retrieved run and checkpoint.
Two equally named checkpoints in different runs are distinct. A published-only run can show
its destination and offer retrieval. A missing local weight cannot silently select another run.

Use the same bookmark operations for the library and Open Recent. Recency may evict a menu
entry. It must never evict an adapter used by a project. On a stale bookmark refresh the
grant. On denied access, keep the ID and ask for the folder in the app's open panel. A
copied project on another Mac can relink an adapter explicitly. A filename alone cannot
identify it. The current recent list has a limit and validates job.yaml on restore.
`ProjectAccess.swift:94–98`, `ProjectAccess.swift:122–145`, `ProjectAccess.swift:152–178`.

### JSON records and their owners

| Record | Proposed fields and meaning |
| --- | --- |
| production.json | `version, projectID, name, assets[]`. Each asset has a stable `assetID`, immutable reference `slug`, display `name`, catalog `role`, optional `adapterID`, optional selected checkpoint, and project-relative picture entries. Picture entries distinguish original and approved cut. Resolve builds by slug and build ID. Derive scene membership from the scene folders and “used in” from the resolved shot routes and planning bindings, including references on participating entities. |
| scenes/<id>/shots.json | A normal `ShotsDocument` with exactly one `PrevisScene`. Its ID and name are the scene's identity and display title. Its `shots[]` owns shot identity, name, keys, camera, plates, canvas, frame count, notes and prompt. Shared blocking lives here once. Keep the existing compiler/exporter inputs. A blocking take ID and a movie take ID are different links. |
| scenes/<id>/scene.json | `version, placements[], chosenTakeByShot`. Its enclosing scene supplies identity. A placement has `placementID, shotID, inFrame?, outFrameExclusive?`. Array order is edit order. Missing bounds mean the full available source span. The map holds zero or one chosen take ID for each shot, whether placed yet or not. Only Choose changes it. Multiple placements of a shot can have different trims. |
| shots/<id>/plan.json | `version, routes[], recipeID, controls`. Each route binds a cast/setting slot to an asset or a text description and selects exactly one method. Adapter selects the library run/weight and strength. Reference selects the picture(s) or exact compatible build and its influence. Text only supplies words. Store render-specific choices here. Read camera, keys, duration, notes and compiled prompt from the Previs shot. |
| takes/<id>/take.json | `version, takeID, shotID, sceneRevision, jobID, origin, parentTakeID?, request, inputs[], execution, cost, outputs[]`. An origin identifies a render or a particular repair. A repair adds its source time range, region/mask or dialogue line. A take stores the settings actually used and survives any later edit to the plan. The next section defines the nested fields. |

Retain the existing PrevisCore shot fields and their meaning. Its prompt carries a scene
revision and the exact text, and its duration measures first-frame to last-frame time.
A planning frame is on a 24 fps grid. A movie also has a duration for its last frame.
Convert between those meanings once when planning the render or projecting an edit range.
`app/PrevisCore/Sources/PrevisCore/Document.swift:212–230`,
`app/PrevisCore/Sources/PrevisCore/Document.swift:405–416`,
`app/PrevisCore/Sources/PrevisCore/Values.swift:326–354`.

A production route for a reference reuses the immutable slug bound on the planning entity
or shot. Joining it to the asset yields its display name. The plan adds the method and
specific build/weight choice. The route resolver emits references for Reference, LoRA
inputs for Adapter, and words for Text only. Pass that same resolution to the prompt
compiler, exporter and submit path so a dormant reference binding cannot leak into Text only.
Existing entity and shot bindings and exporter resolution are at
`app/PrevisCore/Sources/PrevisCore/Document.swift:76–85`,
`app/PrevisCore/Sources/PrevisCore/Document.swift:222–227`, `app/Sources/ShotsMedia/ShotExporter.swift:40–45`.

### What a take preserves

| Field | Contents |
| --- | --- |
| request | Recipe name, version, stage, branches, resolved integer seed(s), shot timebase, expected frame count, complete effective controls including Advanced and defaulted values, and the project-relative path and digest of submitted.json. Include the reviewed prompt, compiled per-beat text and guide timing. Freeze the catalog/version used to label settings so the inspector can explain an older graph. |
| submitted.json | Byte-for-byte body sent to POST /prompt, including client_id and every reachable node, input, connection, override and resolved seed. Construct the bytes once, persist them, then send those bytes. Display settings from this frozen request. Save run-time resolutions such as actual per-beat seeds, generated prompts, resolved dimensions and frame counts as execution results. |
| inputs[] | For each used keyframe, picture, plate, control clip, audio file, mask, RefMod/RefPack or LoRA, record role/slot, relevant project/asset/build or adapter/run/checkpoint ID, source span or transform, digest, retained relative path and the exact staged filename consumed by its graph node. Freeze the bytes actually submitted. Shared identical bytes can be retained once under inputs/. |
| execution | State, attempt/client ID, provider pod ID, prompt ID, actual image digest, node-pack and model versions/digests, hardware/runtime, and UTC times for queue, submit, remote start, remote finish and local delivery. Include reported warnings/failure and any intermediate output consumed by the recipe. Keep the source and precision of each time. A missed report leaves an explicit unknown. |
| cost | Currency, approved hourly rate, quoted range, applied job cap, metered/estimated execution interval, job GPU cost, and the basis of the amount. Preserve uncertainty and later reconcile it against the rental ledger. Keep boot, idle and storage visible as separate rental amounts. Do not charge the same idle minute to every take. |
| outputs[] | Each server output identity and role, local relative path, file format, byte count, digest and receipt of successful download. For playable media record source time offset, measured frame count, rational frame rate/timebase, dimensions, audio tracks and duration. Identify the playable result explicitly. Preserve partial outputs and reports even when the job fails. |

Save the request before the first network write. During execution update the receipt
atomically without changing the request. Use takeID as the Comfy client ID. Recover an
uncertain submit by checking queue and history for that ID on the original server. A
timeout is not evidence that a second paid submit is safe. Download to temporary names,
verify, publish each file and then record delivery. On reopen collect outstanding files
from that job. Retry after a confirmed failure creates a *new* attempt and retains the
failed take's reason and spend. This extends the current save-before-POST and recovery at
`H3CockpitRun.swift:182–221`, `CockpitComfyClient.swift:51–85`, `H3CockpitRun.swift:329–362`.

Replay restores the same input bytes and stage names on compatible compute, instantiates
the saved graph and uses a fresh execution/client ID and output destination. Record those
transport differences on the new take. A late edit, a renamed cast member or a new adapter
build cannot change the original request. Resolve any dynamic seed, “next free” run lookup
and prompt-writer output explicitly before replay. If an exact model or node revision
cannot be restored, identify the missing item before spending. Reproducibility here means
recovering the computation and inspecting its settings. Bit-identical GPU output needs
separate evidence. The graph exposes dynamic run/seed and writer controls at
`Resources/Cockpit/fixed-graph.json:7–16`, `Resources/Cockpit/fixed-graph.json:254–269`.

**Choosing.** Publishing a render or completing a repair never writes
chosenTakeByShot. On Choose, validate that the output belongs to this shot and is locally
playable. If any placement is trimmed, show its existing span and how the replacement
affects it. The safe default keeps the current choice. Ask the user to adjust an out-of-range
trim before accepting a shorter take. Commit the new choice and any approved trim changes
together in scene.json. Add to scene appends a placement explicitly. For a fresh scene,
show unplaced planned shots as available storyboard cards in Shots. Only ordered placements
contribute time to Edit. The chosen mark, Production strip and Edit resolve the same map.

## Migration proposal

1. **Opening an existing folder.** A job.yaml folder opens the adapter journey through its
   existing loader. Register the grant in the adapter library when the user opens or adds it.
   A production.json folder opens Production. New production writes only into a new or
   explicitly selected empty folder. If both identifying files exist, explain the conflict
   before writing. Preserve existing recent bookmarks and demo behavior. Folder recognition
   points are `ProjectAccess.swift:38–47`, `ProjectAccess.swift:154–175`,
   `StudioSessionProjectLifecycle.swift:128–159`. The adapter opener already performs its
   ordinary mapping updates (`StudioProject.swift:194–213`).
2. Folder migration does not copy material from existing adapter folders into productions.

Training, CLI use and local LoRA retrieval continue from the original dataset. Existing
live rentals require their own adoption in P2.

## Compute

### One owner and one job list

Create one app-lifetime Compute service at session construction. Give it exclusive access
to create, resume, stop, reconcile and remove operations. The active lease may be empty.
Retained stopped disks have a separate list with their storage price and outstanding
outputs. Historical jobs keep the lease ID they used. Switching project, scene or adapter
changes a filter or a destination bookmark. It cannot create, replace or forget a rental.

The app-wide store should persist the following before acknowledging the action in the UI.

| Record | Proposed contents |
| --- | --- |
| Lease | Current account fingerprint, provider ID or pending create name, start/resume identity, requested image/template and capabilities, approved price and limits, observed provider state and time, agent/guard report and time, billed intervals, accrued spend and reserve for an unknown interval, disk/volume identity, uncollected result references. Keep credentials in their established credential stores. |
| Job | Stable job ID, kind, enqueue time/order, originating adapter or production/scene/shot IDs, destination grant ID, payload or take request reference, required services/node classes, estimated time and spend, approved ceiling, state, remote run/prompt ID, progress, times and delivery status. Persist a training run's original destination. |
| Policy | One approved rental cap, job-specific ceiling, approved hourly rate, idle deadline and explicit existing idle preference. Use the tightest active ceiling. Record report source, last acknowledged revision and any provider uncertainty. Storage accrues separately after stop. |
| Retained disk | Stopped provider ID, storage terms, last reconciled status, pending files/job IDs and where they belong. Reuse requires a new price check. Remove is a separate destructive action that requires resolving custody. |

Start with one active job and an ordered local queue. A training job may use the agent's
existing multi-GPU allocation and supporting caption service inside that job
(`GPU/GPUWorkspace+Training.swift:370–388`, `pod/docs/POD-SPEC.md:199–236`).
Training, reference build, render and upscale all enter through Compute. Represent new
repair/finish work the same way in P5. Keep data transfer and collection attached to their
originating job. A scene switch must never redirect the result into the open scene.

Before dispatch, resolve the job's folder and inputs, confirm budget, verify image
capabilities and consult the agent report. If a create or POST has an uncertain outcome,
hold the queue at that job until reconciled. Match account, lease, run and attempt when
applying delayed replies. On relaunch, read the store, reconcile app-owned leases with the
provider and reconcile active work before releasing the next job. Only the Mac dispatches
new local queued jobs. A closed Mac can leave one approved job working and the remote
watchdog armed. The waiting list never keeps a paid GPU active on its own.

### Two images first, one explicit swap

Training selects from separate AI Toolkit, Musubi and LTX templates, with captioning
variants. A reference build requires the relevant service. Rendering currently requests
H3 Lab template `9c1fsdxfq5`, ComfyUI on port 8188 and a persistent /outputs mount.
An allocated GPU alone is insufficient for either job.
`GPU/PodTemplates.swift:1–18`, `GPU/GPUWorkspace+ReferenceAssets.swift:103–117`,
`CockpitPodRentalProvider.swift:5–8`, `CockpitPodRentalProvider.swift:93–123`,
`pod/docs/POD-SPEC.md:274–287`.

1. If the verified active image supports the next job, dispatch under the existing approval.
2. Otherwise show the waiting job, why it needs another image, what remains on the current
   disk, the current spend and the replacement quote. Offer **Switch pod** and **Keep current
   pod**. Keep current is the safe default. The existing idle policy still applies.
3. Let current work finish or ask separately before interrupting it. Collect deliverable
   files or explicitly retain them on identified persistent storage. Save the ownership
   record. Request stop for the exact old pod and wait for RunPod's stopped readback. A
   missing connection, a sent stop request or a stale callback cannot authorize a new pod.
4. Obtain a still-valid quote and grant for the replacement. Create or resume only after
   the old lease is confirmed stopped. A changed quote needs fresh approval. If replacement
   fails, keep the old disk and queued job, show the reason, and keep the active slot empty
   or pending reconciliation as appropriate. Keep the spend already incurred.
5. A later compatible combined image can run both jobs on the same lease. P6 changes
   service availability and the need for a swap. It does not introduce a second scheduler.

### One spending and idle policy on both images

Training already enforces the lower rental/run limit, guards output custody and verifies
reported policy against the authorized pod. Cockpit has separate elapsed spend, a startup
grace period and a boot-injected guard that reads the local Comfy queue and uses pod-scoped
stop authority. Preserve the stricter applicable behavior through the change.
`GPU/GPUWorkspace+Lifecycle.swift:157–195`, `GPU/GPUWorkspace+Lifecycle.swift:224–254`,
`GPU/GPUWorkspace+Watchdog.swift:198–206`, `CockpitPodWatchdog.swift:15–42`,
`CockpitPodWatchdog.swift:68–76`, `CockpitPodRental.swift:447–481`,
`Resources/Cockpit/pod_watchdog.py:34–43`, `Resources/Cockpit/pod_watchdog.py:152–174`.

Use one remote policy evaluator and report schema for both runtimes. Start from the agent's
watchdog, which owns tick, stop and retry, and its config/status types
(`pod/agent/src/podagent/watchdog.py:579–641`, `pod/agent/src/podagent/watchdog.py:687–704`,
`pod/agent/src/podagent/watchdog_models.py:21–39`, `pod/agent/src/podagent/watchdog_models.py:107–133`).
Package the shared evaluator in the training agent and the H3 boot payload. Until P6, H3
still needs its small boot entry point, local Comfy activity probe and exact-ID stop
transport. Replace its duplicate Guard arithmetic and heartbeat policy with the common
code. An approved job ceiling must reach that evaluator and be acknowledged before the
job runs. On H3 add a narrow authenticated job/policy control to the render-side agent;
a static boot cap cannot acknowledge a later job-specific change.

For training, read named service activity and run IDs from the agent. For H3, have its
agent report pending/running prompt ID, completed run and activity from Comfy queue/history.
Keep Comfy as the graph executor. Provider readback establishes billing and final stop.
The pod agent's report establishes actual work, idle time and acknowledged protection.
A spinner, a POST acknowledgement or an empty Mac task list cannot establish those facts.

Keep Mac-side countdown, cap stop and the awake assertion while billing may continue.
Carry spend through reboot, sleep and resume. An uncertain offline interval displays a
bounded estimate. A confirmed external decrease tightens the budget. Raising a cap requires
a safe-default window alert. Hard limits override work and output holds. Preserve the
provider/account/image and Secure Cloud checks when sending a key, pod-scoped identity
on H3, and persistent disk custody when the Mac is absent.
`GPU/SavedPod.swift:4–44`, `GPU/GPUWorkspace+Watchdog.swift:30–42`,
`GPU/GPUWorkspace+Lifecycle.swift:182–206`, `CockpitPodRental.swift:425–430`,
`Resources/Cockpit/pod_watchdog.py:46–88`, `docs/ADR-LOG.md:143–185`.

**Stop everything** is reachable from the footer, Launcher and Compute while work may bill.
Stop now in Compute uses the same action. Halt dispatch first, cancel queued starts, stop
active work, preserve or collect pending outputs and verify the provider stop. Close/quit
uses the same lease and window prompt. Return stops a billing pod or collects uncollected
results when that decision is in front. Keep running shows hourly price, spend so far,
storage and the actual verified protection while the app is closed. Failed stop keeps
the window and its remedy available. Use one window alert for a blocking failure.
`AppLifetime.swift:81–103`, `AppLifetime.swift:107–132`, `StudioRootView.swift:410–429`,
`app/DESIGN.md:89–102`, `app/docs/PRODUCTION-DESIGN.md:65–68`.

### Footer compute line

The brief enumerates seven states. **Queued** is the proposed eighth for a job awaiting
approved compute. Keep billing visible whenever a queued job coexists with a live lease.
The line opens Compute from every screen, including full-window review.
`app/docs/PRODUCTION-DESIGN.md:36–37`, `app/docs/PRODUCTION-DESIGN.md:51–61`.

| Footer state | When to display it and what the reader sees |
| --- | --- |
| No GPU | No pending start, active lease, retained stop to report or waiting job. “No GPU.” Opening Compute shows offers without renting. |
| Queued | Work is waiting without a billing pod. Show job/count, destination and next action, such as approving an image swap. Include retained-storage cost where applicable. |
| Preparing | Approved lease is billing while it boots, downloads or waits for verified readiness. Show hourly rate, elapsed spend and the waiting job. |
| Running a job | Fresh agent report identifies executing work. Show its name, destination, actual progress where known and spend against cap. |
| Idle | Fresh report confirms no active work. Pink dot plus words: “Idle · stops in N min”, spend and rate. Describe the user's explicit keep-running preference if in effect. |
| Stopping | Stop is underway, including a watchdog trigger. Keep “Stopping” and the last known spend until matching RunPod readback. |
| Stopped | Provider confirmed stop. Retain final spend or marked estimate. Show the retained disk/volume price, and Collect when results remain. |
| Status unknown | Show last agent contact and last provider observation, possible billing, and Check status/Stop. Preserve outstanding job and the ban on another start. |

A pending stop takes precedence until confirmed. If contact is lost during it, add the last
observation to “Stopping.” After an unconfirmed stop failure show Status unknown. During
a live lease, show its preparing/running/idle condition with waiting jobs as context.
After a confirmed stop, show its receipt and storage even if the next job is waiting.

## Delivery slices

Keep P1–P6 in the requested order, with P4.5 (added on the owner's 2026-12-07 decision)
between P4 and P5. P1 delivers reusable assets and scenes without needing a rental. P2
removes competing billing paths before P3 adds render entry points. P4 establishes the
exact cut that P5 can be paid to finish. P4.5 moves the render nodes and the render image
into this repository, so P5's repair and finishing nodes are built here from the start.
P6 removes an expensive swap after both individual image paths work. Sizes are relative engineering estimates.

### P1 — Shell, production folders and Cast & World (L)

**User result.** From Launcher, choose **Train an adapter** or **Start a scene**. Starting
a scene opens New scene with a project picker defaulting to the current production.
Choose an existing production or create one through a native folder panel, enter the
scene name, and open Shots. Cancel leaves the current project and selection intact.
The design's first canvas said “Start a production”. Use the later separate-project/scene
flow and the requested **Start a scene** label (`app/docs/PRODUCTION-DESIGN.md:53`,
`app/docs/PRODUCTION-DESIGN.md:90–92`).

**Screens.** Title-strip project switcher. Make a scene contains Production and Cast &
World at project level, followed by the project's named scenes. Expand the open scene to
show Shots and Edit. Train an adapter lists in-progress adapters and opens the selected
journey, independent of project. Provide the full adapter library through that group.
Keep Settings at the bottom. Preserve Open Recent, demo and Help.

Production on an empty project gives a short actionable checklist. On return show the
newest available result as a print, a small “waiting on you” list and a strip of the scene
so far. Choose the current scene or resume a named shot directly. With only blocking
available the strip uses storyboard frames. P1 Edit can show this ordered storyboard;
P4 supplies trimming and export. Keep the existing planning editor reachable from Shots.

Cast & World groups people, outfits, items, places and styles. Each asset page shows its
linked adapter and training destination, pictures with cut-on-white review, per-format
token cost, audit reason and fix, and the shots that use it across this project. Allow an
asset with pictures or words before a LoRA exists. Preserve the underlying roles for
motion, audio and other references when copying an individual asset across projects using the
existing build copier. A later change to the source build cannot change the copy.
`app/Sources/ShotsMedia/ReferenceAssetRole.swift:3–21`, `CharacterCutReview.swift:10–51`,
`ReferenceTokenCalculator.swift:17–20`, `ReferenceTokenCalculator.swift:142–147`,
`ReferenceAssetAudit.swift:102–118`, `ProjectReferenceLibrary.swift:73–104`.

**Implementation order and files.**

1. Add `Production/ProductionProject.swift` and `Production/AdapterLibrary.swift`. Implement
   folder recognition, production.json, library entries, scoped access and the new-scene
   write first. Take project/scene identity from disk on open. Preserve dataset create/open
   and add the production case at the panel, recent restore and session entry points.
   `ProjectAccess.swift:10–48`, `ProjectAccess.swift:152–178`, `StudioSessionProjectLifecycle.swift:81–109`.
2. Change StudioWorkspace into a route that carries project, scene or adapter identity as
   appropriate. Keep StudioStep. Give StudioSession separate selected production, selected
   scene and adapter context. Flush the opened planning store and save drafts before
   changing context. Update sidebar, title, footer and Go/File menus together. Remove the
   dataset-presence check from production routing. `StudioSessionShots.swift:6–38`,
   `StudioRootView.swift:70–100`, `StudioRootView.swift:344–373`, `ConceptStudioApp.swift:34–48`.
3. Add `Production/ProductionHome.swift` and `Production/NewSceneSheet.swift`. Update
   WelcomeView to present both doors equally. Pass the open scene's ShotsStore, project
   asset root and plate root to the existing editor. Use its undo and flush path on the
   scene-specific shots.json. Avoid a second scene picker inside that editor.
   `WelcomeView.swift:3–39`, `Shots/Workspace/ShotsWorkspaceView.swift:4–35`,
   `Shots/Model/ShotsStore.swift:24–58`, `Shots/Model/ShotsStore.swift:205–209`.
4. Evolve ReferencesView and ProjectReferenceEditor into Cast & World using a production
   directory and selected asset as inputs. Today those views read session.project and its
   training state. Remove that dependency for production assets. Retain the concept-linked
   editor when opened from a dataset. Reuse receipt scanning, the build selector, approved
   cuts, independent reference builds and source restoration.
   `ReferencesView.swift:55–69`, `ReferencesView.swift:176–179`,
   `ProjectReferenceEditor.swift:215–234`, `ProjectReferenceLibrary.swift:6–18`,
   `ProjectReferenceLibrary.swift:411–430`, `GPU/GPUWorkspace+ReferenceAssets.swift:125–149`.
5. Keep References, Shots and Cockpit available in the adapter journey, including actions
   for outstanding Cockpit receipts.
   Keep current stop/quit protections during P1. Show the actual existing rental(s) if
   present in the footer. The single-lease guarantee ships in P2.

**Data and migration.** Write the production, scene and library records described above.
Production projects start fresh. Start plan.json when production-specific routes are edited.
Existing job.yaml folders open as adapter journeys and keep their shared dataset format.

**Behavior tests.** Create two scenes in one production with different blocking for the
same cast member. Reopen each and verify names, poses, shared asset usage and independent
edits. Open the same adapter from a second production and retrieve the original run.
Relink a moved bookmark and check a same-named folder cannot replace it implicitly. Copy
a Cast & World asset under a slug collision, then read the copied source after the
original is unavailable. Verify cancelling New scene leaves no selectable half-scene.
Use temporary folders and existing contract/copy tests as anchors.
`app/Tests/ConceptStudioTests/TestSupport.swift:29–48`,
`app/Tests/ConceptStudioTests/ProjectContractTests.swift:376`,
`app/Tests/ConceptStudioTests/ProjectReferenceLibraryTests.swift:214–243`.

**Acceptance.** On a Mac, make two scenes, use the same person in both, close and reopen
from the switcher, follow “used in” to the correct shot, then open the linked adapter at
its saved step. A CLI dataset still opens directly. The demo can exercise navigation and
practice media offline; its simulated status remains visible.

**Risks.** Project switching currently replaces the GPU workspace in some cases, and a
view hook writes its projectFolder from selection. Preserve current busy-work protections
until P2 binds jobs to their destinations. A recent-list eviction or revoked bookmark
must leave asset links repairable. `StudioSessionProjectLifecycle.swift:53–64`,
`StudioSessionProjectLifecycle.swift:97–109`, `StudioRootView.swift:433–446`.

### P2 — One Compute service (L)

**User result and screens.** Open Compute from the persistent footer or Launcher. See the
single lease, mixed jobs, selected job detail, quote, spend, remaining budget, idle stop,
retained storage and Stop now. Cloud GPU opens Compute focused on the adapter's training
job and rental controls. Monitor opens the same view/job with curves, log, TensorBoard,
collection, comparison and delivery actions. Training still configures the recipe.
Before a run exists, show the selected adapter's planned job and quote. With several runs,
follow the explicitly selected run. The footer always reports the app-wide lease, even
while viewing a different job. `StudioRootView.swift:364–372`, `app/docs/APP-BRIEF.md:55–58`,
`app/docs/PRODUCTION-DESIGN.md:88`.

**Types and files.** Add `Compute/ComputeService.swift`, `Compute/ComputeJob.swift` and
`Compute/ComputeView.swift`. Move the single lease record out of SavedPod and
CockpitPodRental. Keep training-specific calculation, recipe and result code with the
training job. Keep Cockpit graph submission in CockpitComfyClient. Make GPUJourneyView,
Cockpit rental controls, Welcome, settings, footer, close and quit delegate to the same
service. Remove their independent rental ownership. Resolve each job’s destination bookmark at
dispatch and delivery; retire the selection-driven projectFolder write for running jobs. Change both remote watchdog entry
points as specified above. `GPU/SavedPod.swift:13–44`, `CockpitRentalReceipt.swift:9–30`,
`GPU/GPUWorkspace+Training.swift:62–76`, `GPU/GPUWorkspace+Training.swift:307–324`,
`StudioSessionProjectLifecycle.swift:296–312`, `AppLifetime.swift:273–299`.

Deliver the mixed list using the existing training, standalone reference build, Cockpit
render and dataset upscale actions. Include a training job from its planning stage and
retain its job/run link through result collection. Redirect all app-managed starts,
including resume of parked disks, through the single active slot. Preserve an explicitly
configured external Comfy endpoint as a distinguishable external connection for existing
receipts. Reconnecting to collect one cannot start a second app rental or masquerade as
the managed lease. Production render dispatch goes through Compute.

**Data and migration.** Atomically write compute.json before retiring the three legacy
keys. Read every active, kept and Cockpit receipt, deduplicate by provider/account ID,
carry forward cost floors, run caps, watchdog acknowledgment, retained files and storage.
An unknown-ID create is still a possible live rental. Match by its saved create identity.
If two legacy pods actually bill, show both under recovery with individual exact-ID Stop
and Stop everything. Block new rentals until reconciled to one or zero. The one active
slot must never hide a pre-existing bill. Once the new store is committed, relaunch reads
it once even if retiring an old key was interrupted.
`GPU/GPUWorkspace.swift:263–264`, `GPU/GPUWorkspace+KeptPods.swift:46–68`,
`CockpitPodRental.swift:202–206`, `CockpitPodRental.swift:295–319`, `GPU/SavedPod.swift:13–44`.

**Behavior tests.** Race Train and Render with provider replies held. Observe a single
create; the incompatible job waits. Lose the old stop reply during a swap, then relaunch.
Only matching stopped readback releases the next create. Reopen from Monitor after selecting
another project and deliver the weights to the originating dataset. Recover two real-shaped
legacy records including pending outputs. Reconcile stopped storage without summing spend
twice. Drive cap expiry during boot, idle expiry after work, unknown activity, delayed
wrong-account replies and loss of the Mac heartbeat against the common remote evaluator.
Retain the proved distinction between a local shutdown and provider stop.
`app/Tests/ConceptStudioTests/PodWatchdogAuthorityTests.swift:62–89`,
`app/Tests/ConceptStudioTests/PodWatchdogAuthorityTests.swift:126–160`,
`app/Tests/ConceptStudioTests/CockpitRentalProtectionTests.swift:9–37`,
`app/Tests/ConceptStudioTests/CockpitRentalProtectionTests.swift:115–151`.

**Acceptance.** Queue a reference build and H3 render on the separate images, collect the
build, approve the swap and collect the movie. Record both pod IDs, provider stop time and
next create time, job receipts, rental spend and storage. Confirm the footer, quit alert
and filtered Monitor agree while switching scenes. Verify offline idle/cap and final
provider stop on the paid path before claiming real billing protection.

**Risks.** Exact template capabilities, startup time, retained disks and ambiguous provider
replies determine whether a swap is safe. An H3 control channel must preserve its
pod-scoped authorization. The shared watchdog needs to ship on both separate images in
this phase. A common Mac label alone does not enforce a limit after quit.

### P3 — Shot page, render receipts and Take review (L)

**User result and screens.** Open a shot, check its plan, render a set of takes, compare
the same moment, then Choose. The short plan strip shows keys, duration and prompt,
with a route into the existing blocking editor. Large prints of takes lead the page.
Selection opens the inspector or review. Only the chosen print receives the orange
grease-pencil mark and the accessible “Chosen” label. Full-window Take review uses
the charcoal film-back. Its Close action returns to the same shot, scroll position
and selection. `app/docs/PRODUCTION-DESIGN.md:17–25`, `app/docs/PRODUCTION-DESIGN.md:42–49`.

**Inspector.**

- Who and where is per participant or setting. Adapter requires a compatible retrieved
  checkpoint and exact weight. Reference requires approved pictures or a compatible built
  reference. Text only allows a description without staging a LoRA or picture. Show which
  input is missing, with a direct route to its asset page or training run.
- Offer **Clip, up to 15 s** and **Long take, 15–60 s** as two presets over H3CockpitGraph.
  At 15 seconds either explicit choice is valid. Default the duration-based suggestion to
  Clip. Show the effective snapped frame count and duration before queueing. “Number of takes”
  means independent attempts with their own receipts. Keep it separate from the graph's
  shot_count within a single attempt.
- Proposed seven visible settings are duration (edits the shot plan), aspect ratio (edits
  its canvas), resolution, take count, seed behavior/value, generation steps and sampler.
  Expose route strength beside its input. Advanced exposes the remaining catalog settings,
  including per-window controls, branch choices, prompt/audio settings and stored overrides.
  Preserve values when the inspector closes. Only applicable fields contribute to execution.
  The graph defines run seed, aspect ratio, megapixels, continuity windows, steps and sampler
  at `Resources/Cockpit/fixed-graph.json:7–53`, `Resources/Cockpit/fixed-graph.json:93–97`.
- Translate total requested duration to a validated sequence of window/beat lengths within
  the chosen recipe. Use the reviewed shot prompt and keys. Capture any generated per-beat
  text. Test at 15, just over 15 and 60 seconds. The current ordinary form validates seconds
  **per shot** at 2–33; manual mode admits 0.2–150. The graph already has one-take continuity,
  overlap and window settings. Increasing a text-field limit would not demonstrate a
  continuous 60-second output. `H3CockpitGraph.swift:11–26`, `H3CockpitGraph.swift:76–80`,
  `Resources/Cockpit/fixed-graph.json:38–54`, `H3CockpitGraph.swift:527–549`.
- Quote the batch from the approved rate and comparable observed duration for this image,
  resolution, length and settings. Show the estimate basis and likely boot/swap cost
  separately. If timing is unmeasured, show the rate and authorized spending ceiling with
  “duration not measured”. Never display a fabricated precise total. Render with a new
  rental always leads through the price confirmation.

**Shot states.** Empty offers Plan shot. Planned offers Render takes with price. Queued
identifies the waiting job. Preparing shows billing and readiness. Rendering shows the
agent's actual job and progress. Arrived offers Review takes. Chosen offers Add to scene
or Next shot. A later batch can run while the mark stays on the chosen take. Failed keeps
reason, incurred spend, partial outputs and Retry. Blocked shows “Fix N issues” with links
for unavailable weights, a backdrop on a required cut, an unresolved input or an exceeded
cap. A blocking operation has one window alert; its state and remedy stay on the shot.
`app/docs/PRODUCTION-DESIGN.md:59–68`, `StudioRootView.swift:410–429`.

**Implementation and data.** Add `Production/ShotPage.swift`, `Production/TakeRecord.swift`
and `Production/TakeReview.swift`. Freeze the plan revision and resolved routes on
enqueue. Reuse ShotPromptCompiler and ShotExporter for prompt facts, keys and control clips.
Add the small staging operation necessary for weights and reference builds: install the
specific verified bytes on the render pod and resolve the server's actual model/reference
name. An image upload is sufficient only for an input socket that accepts input media.
Cockpit currently reads the server's LoRA menu and uploads media to upload/image.
`app/Sources/ShotsMedia/ShotExporter.swift:16–59`, `app/Sources/ShotsMedia/ShotPromptCompiler.swift:288–338`,
`CockpitComfyClient.swift:145–161`, `CockpitComfyClient.swift:179–189`,
`H3CockpitGraph.swift:484–524`, `H3CockpitGraph.swift:582–596`.

Build submitted.json from the actual reachable graph after inputs are staged, use the
persisted body in CockpitComfyClient, and write take.json as specified above. Replace
the single-receipt assumption in H3CockpitRun for production renders. Use the same
execution path for both presets. Stop a rejected graph before marking the take as running.
Capture local collection separately from remote completion. Render only one attempt at a
time on the active lease. `H3CockpitGraph.swift:322–338`, `H3CockpitRun.swift:187–221`,
`CockpitComfyClient.swift:51–66`, `CockpitComfyClient.swift:192–215`.

**Review time.** Use one shot-time clock, integer frame cursor and marked span for both
views. Side by side shows A and B at that cursor. Flip switches A/B while preserving time.
One enlarges the selected take. Start both at the same host time, seek both on scrub,
pause both before stepping, and ignore stale seek completions. Map the common time
through each file's recorded start and presentation timestamps. If B is shorter, display
“Outside this take” for B. Never stretch B or move A to make their end frames match.
Listen to one selected audio track at a time. Show frame counter, scrub bar, I/O handles,
original settings and seed. Choose writes scene.json. P5's Repair consumes the marked span.
Use the existing single-item viewer's framing where appropriate but give this page its own
transport. `MediaViewer.swift:184–232`, `app/PrevisCore/Sources/PrevisCore/Values.swift:353–358`.

**Migration.** Cockpit drafts, receipts and completed media stay in their adapter folders.
Production Shot pages read their own plans and take records. Productions without a plan
or takes open directly into the empty/planned Shot state.

**Behavior tests.** Capture POST bytes with the Comfy stub, compare them to submitted.json
and check displayed seed and Advanced values after changing the draft and reopening.
Replay after a source picture and library weight are replaced; verify the original input
digests reach the request. Interrupt between POST and acknowledgement, and during output
two of three; recover one remote job and all three outputs. Render B after choosing A
and reopen Edit. Choose a shorter B against a trimmed A, cancel the alert, then check
both choice and trims. Review two frame-numbered clips with different start times and
lengths, flip at a cut and step backward. Compare displayed frame identities and I/O spans.
`app/Tests/ConceptStudioTests/CockpitComfyClientTests.swift:7–20`,
`app/Tests/ConceptStudioTests/H3CockpitRunTests.swift:8–24`,
`app/Tests/ConceptStudioTests/H3CockpitRunTests.swift:81–106`,
`app/Tests/ShotsMediaTests/CleanVideoTests.swift:12–38`.

**Acceptance.** Render two takes of one planned shot. Change seed, preset and reference
build before opening the earlier take's inspector. Read its exact settings and original
inputs, choose it in review and render again. Close and reopen into the same choice.
Verify a 60-second Long take returns one continuous playable result with the requested
timing, and that restarting a paid request cannot accidentally duplicate it.

**Risks.** Installed graph settings and node availability vary. Graph installation imports
values while preserving app wiring (`H3CockpitGraph.swift:143–166`, `H3CockpitGraph.swift:174–198`).
Bind the receipt to what was submitted and what the server executed. A model filename
without versioned bytes, a remote-only source or an uncaptured prompt-writer result makes
exact replay incomplete. Surface that issue before accepting a reproducible production take.

### P4 — Edit and export on the Mac (L)

**User result and screens.** Edit has a dark Scene viewer above an ordered strip on the
light work surface. Add and reorder placements. A shot with no chosen take keeps its
storyboard card and intended duration in the strip. Drag or key in trims. Playback and
export resolve the same chosen takes and source ranges. Show the specific missing take
or output before exporting a finished movie, so a hole in the scene cannot silently
disappear. `app/docs/PRODUCTION-DESIGN.md:21–22`, `app/docs/PRODUCTION-DESIGN.md:48–50`.

**Implementation and formats.** Add `Production/SceneEditView.swift` and
`app/Sources/ShotsMedia/SceneExport.swift`. Read scene.json in placement order, resolve
each chosen take, and turn its half-open trim into a rational CMTimeRange. Derive sequence
start times by accumulating placement durations. Freeze this list once at export so
changing a choice mid-export cannot change the second half of the file. Keep shots.json
and the original movie bytes untouched by trimming.

- **Movie.** Build an AVMutableComposition from the resolved ranges including audio.
  Apply a video composition for the selected scene canvas, orientation and cadence.
  Encode a ProRes .mov or H.264 movie with AVFoundation. For a requested codec/container
  use AVAssetReader/AVAssetWriter when an export preset cannot give those exact settings.
  Preserve intentional silent shots and maintain sync across cuts.
- **Each shot as its own clip.** Write one trimmed finished clip per placement in edit
  order; include ordinal and shot name so repeated placements cannot overwrite each other.
  Use the same source range, codec, transforms and audio treatment as the scene export.
- **FCPXML edit list.** Write format and asset resources, the sequence spine, asset-clip
  offsets, source start times, rational durations and file URLs. Escape user names and
  preserve repeats. Reference durable local media that the edit recipient can locate.
  For unresolved placements, export an identified timed gap if requested and disclose it.
  Validate by importing the list in Final Cut and relinking a moved media folder.
- **Loudness.** Decode the trimmed program audio on the Mac. Measure integrated loudness
  and peak, calculate gain for the user's export target, apply it with headroom and write
  the track through AVFoundation. Show before/after measurements. A silent scene remains
  silent. Use the scene's gain for its individually exported clips so reassembly sounds
  the same. Represent applicable gain in FCPXML or reference the locally prepared audio
  when the edit-list format cannot represent the processing exactly.

All media decode, composition, audio processing and encode run in the sandbox. Generate
XML with Foundation. Choose destinations using native panels and security scopes.
No ffmpeg or other subprocess. Stage outputs on the destination volume and publish only
complete files. Cancel removes staged output and leaves an existing export intact.
The package writer already uses AVAssetWriter for fixed-cadence H.264 guides and the
media editor already uses AVAssetReader/AVAssetExportSession. The scene export needs
audio, trims and a ProRes path in addition to those precedents.
`app/Sources/ShotsMedia/VideoWriter.swift:5–26`, `MediaEditor.swift:340–345`,
`MediaEditor.swift:422–429`, `app/docs/APP-BRIEF.md:153–155`,
`Shots/Workspace/ShotsExportFolders.swift:42–59`.

**Migration.** Read the P1/P3 edit record. A placement with no trim uses the measured full
playable range. An inaccessible file remains a named storyboard/missing-media position
until relinked.

**Behavior tests.** Use short frame-labelled, audible clips. Trim a frame off either side,
reverse two placements and repeat one. Decode the ProRes and H.264 exports and check
boundary frames, times, track presence and audio sync. Reassemble the separate clips and
check duration, order and gain. Parse the XML and resolve source file, trim and rational
offset for every placement including a gap. Check silent input and mixed loud/quiet inputs.
Cancel mid-write and reopen the previous output. The frame-exact and cancelled-write
tests provide local media examples (`app/Tests/ShotsMediaTests/CleanVideoTests.swift:12–38`,
`app/Tests/ShotsMediaTests/CleanVideoTests.swift:67–100`).

**Acceptance.** With no GPU rented, edit three placements and export in each mode to a
user-selected folder. Open the movies, step the cut frames and listen at the cuts. Import
the FCPXML and compare the edit positions to ConceptStudio. Reopen the scene and extend a
trim into the original take. Shortening it in the first export must have preserved those frames.

**Risks.** Mixed canvas sizes, nonzero source starts, video with no audio, variable frame
timing, codec support and portable media URLs all affect the cut. Probe the actual writer
settings before export; report an unavailable codec through the single failure path.
Do the file-grant acceptance from a signed sandboxed app. A temp-folder test cannot
establish that a chosen export folder can be reopened on the user's Mac.

### P4.5 — Render nodes and render image in this repository (L)

**Why.** The owner decided on 2026-12-07 that all render node code the app depends on moves
into this repository, which becomes its only home (open decision 4). Today the app's render
pod (template `9c1fsdxfq5`, `CockpitPodRentalProvider.swift:5`) boots `boot-v2.sh` from
the owner's private Hugging Face pod kit. That script applies the ClipLoops cockpit pack
from a kit overlay built from the private prime-studios repository
(`environments/custom_nodes/ComfyUI-MMH3-ClipLoops`: `cockpit.py`, `frozen.py`,
`takes.py` hold the Long take and frozen hand-over) and moves ComfyUI-H3Forge to
`3179e04` (its window and overlap engine is mainly `h3forge/context.py`). If that step
fails, the image's older `23035a4` stays and a one take blends its overlaps. Nobody without
access to the private kit can boot the app's render pod. The copy of the pack in
fourth-wing-comfy is an old version and is not a source.

**User result.** Renders, Long takes included, run on an image built from this repository
and published by its own release process. A user's own RunPod account can boot it with
no private repository. The same Clip or Long take request renders the same way as on the
kit pod. Compute names the render image and digest in the rental receipt.

**Import.** Copy, not reimplement:

- **ComfyUI-H3Forge** at `3179e04`, the revision pods run today. It is Apache-2.0: keep
  its LICENSE and attribution and record the source commit. It includes the masked
  interval renoise nodes P5 needs.
- **ClipLoops** at a recorded prime-studios commit. Bring the nodes the app's graph uses
  (`MMH3*` in `Resources/Cockpit/fixed-graph.json`), the modules they import, their web
  extension and their tests (`test_frozen_hand_over.py`, `test_long_take_handoff.py`
  and the other `test_cockpit_*` files in prime-studios `tests/`). Compare the import
  with the kit overlay pods run (`h3-cockpit-nodes-20261203c`) and list every difference.
- Keep pack directory names, Python module names, node class names and input names
  unchanged, so the app's graph, `station-fields.json` and existing take receipts stay
  valid.
- **Screen before publishing.** This repository is public and prime-studios is private.
  No keys, tokens, personal paths or project canon (Fourth Wing material, `pipeline/canon`)
  come across. API keys stay environment-supplied. Report what was left out and why.

Third-party packs the graph needs (rgthree, LoRA Manager, KJNodes, VideoHelperSuite, the
H3 int8 backend and the Fun ControlNet nodes), ComfyUI itself and the models stay
external. The image installs each at a pinned revision or digest, recorded in
`pod/images/README.md` with its licence. Model downloads use public sources or the user's
own Hugging Face account. The kit's `weights-manifest.json` and `boot-v2.sh` in
prime-studios `environments/pod-kit` are the reference for what a render pod needs. A
weight available only from the private kit is an owner question, not a silent substitute.

**Image and template.** Add `pod/images/Dockerfile.render`: ComfyUI, the in-repo packs,
the pinned third-party packs and the pod watchdog with P3's `/take-input`. Follow the base
image's rules: every pin explained, nothing secret at build time, caches off. CI builds and
lints it like the other images. Publishing the image and creating the RunPod template are
owner-approved steps. `CockpitPodInventory.templateID` and the boot-command check move to
the new template only after acceptance; until then the kit template stays.

**Behaviour tests.** Run the imported H3Forge and ClipLoops tests in CI with ruff and the
pinned Python. Add a contract test: every node type in the fixed graph is provided by an
in-repo pack or a pinned third-party pack, and every app-driven input name exists on the
in-repo node that receives it.

**Acceptance.** With the owner's approval of GPU, rate and cap, render one Clip and one
Long take with the same seed on the kit template and on the new template. Compare frames,
audio and timing, and step the Long take's window hand-overs. Then freeze the originals
with a pointer to this repository: the ClipLoops directory in prime-studios and the
ComfyUI-H3Forge README. Archiving the H3Forge repository, and switching the owner's own
kit pods to install from here, are separate owner steps.

**Risks.** ClipLoops imports ComfyUI internals (`comfy_extras.nodes_minimax_h3`,
`comfy.nested_tensor`), so the ComfyUI pin must match what the kit runs. Its writer and
GPT Image nodes call external services. The kit applies overlays at boot, so what pods run
may differ from either source repository; the overlay comparison is what establishes the
starting point.

### P5 — Repair a take and finish the cut on the pod (L)

**User result and screens.** In Take review mark I and O, then choose **Repair span**,
**Repair region**, or **Repair dialogue line**. Price the marked operation before adding
it to Compute. Return a new linked take beside its parent. Choose is still explicit.
From Edit request upscale or frame interpolation on the trimmed placements. Show each
placement's estimated cost, completion and collected finished clip.

**Implementation and formats.** Add `Production/TakeRepair.swift` and
`Production/SceneFinishing.swift`. Use P3's submission and receipt writer and P2's queue.
A repair request records parent take, exact time range, source output digest, prompt or
dialogue change, region/mask bytes and coordinates where applicable, seed and resolved
settings. Stage the needed source context on the pod and return a full-length child aligned
to the parent's shot time. Preserve original video/audio outside the repaired range. For
a dialogue-only replacement keep picture timing and record the new line/audio input and
mix boundaries. Refuse an empty range, incompatible mask or missing required node before
a paid submission. Show the parent alongside the returned child at the first changed frame.

For finishing, resolve and freeze the edit first. Stage only the chosen, trimmed placement
or a frame-exact extract of it. One interpolation request takes input from one placement.
The outgoing and incoming frames of a cut can never be an interpolation pair. Preserve
duration and audio sync when changing output cadence. Record `placementID, sourceTakeID,
sourceDigest, trim, operation, targetRate/size, settings, jobID, cost, outputs` in a
placement finish receipt under scenes/<id>/finishes/<job-id>/. Edit uses a collected
finished clip only when its source, trim and settings match. A matching finish starts at frame zero
of its own media. Export its whole finished span so the original in-point is never applied
twice. A subsequent trim or choice
restores the source preview and shows the existing finish as out of date. P4's movie,
clips and edit-list export use this same resolution. No paid operation runs on export
without explicit approval.

Reuse the existing upscale stage/run/download operation, which presently accepts dataset
samples. Pass the trimmed production input and its output owner explicitly. Add the
interpolation and repair operations only for capabilities actually installed on the selected
pod. Keep these node/workflow changes remote. `GPU/GPUWorkspace+Upscale.swift:66–110`,
`pod/docs/POD-SPEC.md:962–969`, `H3CockpitGraph.swift:322–338`.

**Pin dependency.** The owner-supplied build constraint is that masked interval renoise
needs H3Forge nodes newer than the pod kit's pinned commit. Found 2026-12-07: the kit's
boot script already installs H3Forge `3179e04`, which contains the renoise nodes
(`fb186b9`); the image snapshot's `23035a4` is only the fallback. After P4.5 the nodes
are in this repository at that revision. The checked-in graph's H3Forge guidance node
is visible at `Resources/Cockpit/fixed-graph.json:528–536`; it cannot establish support
for masked interval repair. At build time identify both kit revisions, confirm the actual
node signatures on the installed image, and show the owner the graph compatibility and
render results before changing the pin. Until approved, expose the unavailable repair
with its reason. Independently supported finishing and dialogue operations can ship.

**Migration.** Existing takes acquire no synthetic repair metadata. A parent link and
finish receipt are written only for newly requested work.

**Behavior tests.** Repair a known interval and compare decoded frames/audio outside it.
For a region, compare unmasked pixels inside the span as well. Check coordinate transforms
for a resized viewer. Finish two clips that end and begin in different solid colors.
Observe two independent interpolation inputs and no blended cut frames. Change one
placement's trim during a finish; the collected clip must still be attributed to the
old range and cannot replace the revised cut. Check no dispatch when masked nodes are
absent. A repair retry and a newly completed repair must both preserve the chosen parent.

**Acceptance.** Watch parent and repaired child locked to the same time, choose the child,
finish a two-shot cut and export it. Step both sides of the cut and verify source fidelity,
audio sync, finished duration and spend. Count masked interval repair as delivered only
after a real compatible, owner-approved node revision has produced a collected result.

**Risks.** A repair may require context outside the requested span. Confine replacement
to the approved interval/region and preserve the source for comparison. A changed node pin
can affect working Clip and Long take graphs. A pod-side success with an undelivered file
still leaves the job in collection.

### P6 — Train and render on the same pod image (L)

**User result and screens.** Train an adapter, collect it, build a reference and render a
shot from the same approved rental. Compute names the installed services, shows the queued
handoff and meters one continuous lease. Where a specialty trainer still requires its own
image, it follows the existing explicit swap until that capability has passed acceptance.

**Implementation and data.** Add a vetted `pod/images/Dockerfile.production` based on the
agent base and a supported trainer image. Start with the trainer needed for the complete
reference-build/H3 render walkthrough. Install the rendering runtime, ComfyUI, required
node revisions and model staging in that image. Publish a digest-pinned template and
extend GPU/PodTemplates.swift to select it for compatible jobs. Report named trainer,
reference-builder, Comfy and finishing capabilities from the agent. Reuse the one
watchdog, exact-ID stop and job list from P2. The current training templates are chosen
by trainer and captioning variant, and the base packages podagent. Each trainer image
adds its own runtime. `GPU/PodTemplates.swift:1–18`, `pod/images/Dockerfile.base:130–131`,
`pod/images/Dockerfile.aitoolkit:14`, `pod/images/Dockerfile.musubi:15`,
`pod/images/Dockerfile.ltx:17`, `pod/docs/POD-SPEC.md:274–287`.

Release GPU memory and stop conflicting services between jobs. Stage retrieved weights
under their verified checkpoint identity and make the exact Comfy name available before
render dispatch. Cold model downloads and service transitions belong in the charged
preparation interval. Keep weights, checkpoints and outputs on the specified persistent
mounts. Capture the new image digest and component versions in each take.

**Migration.** No change to production or adapter files. New leases can select the combined
template; existing separate-image leases and retained disks stay identifiable and
collectable. Never change the runtime of a running job or interpret a template change as
a change to an already-created pod (`GPU/PodTemplates.swift:1–5`).

**Behavior tests.** Against the assembled image, query installed services, train a small
supported fixture, collect its checkpoint and submit a short render using that checkpoint.
Force a service-start failure and check the next job remains queued, the same cap is armed
and the previous result is retrievable. Check renderer activity prevents idle-stop during
execution and releases the idle timer afterward. Compare maximum VRAM and cold-start
time against the chosen GPU, and verify output mounts survive a confirmed stop/resume.

**Acceptance.** On one priced GPU, complete training → reference build → H3 render →
local collection. Confirm the same provider pod ID on all jobs, no intervening create,
a single spend history, and provider-confirmed idle stop with the named outputs retrievable.
An image build or successful health response alone does not demonstrate the handoff.

**Risks.** Trainer/Comfy dependency conflicts, CUDA or VRAM constraints, cold boot time
and disk footprint can erase the savings from avoiding a swap. Use isolated runtime
environments inside the image where the concrete dependency conflict requires them.
Enable a capability only after the full job completes on that image.

## Keyboard and presentation

| Context | Keys and effect |
| --- | --- |
| Adapter journey | ⌘1–⌘9 follow StudioStep raw values in the selected adapter. Preserve ⌘[ / ⌘] for Back and Next. Keep unavailable steps unavailable without renumbering. Cloud GPU and Monitor keep their keys while showing filtered Compute. |
| Production (proposal) | ⌥⌘1 Production, ⌥⌘2 Cast & World, ⌥⌘3 Shots in the open scene, ⌥⌘4 Edit in the open scene. Keep ⌘0 as the existing shortcut to Shots where a scene/planning document is available. Disable scene commands without an open scene. |
| Take review | Space plays/pauses both, ← and → step one frame, I marks the current frame as the start, O includes the current frame as the last frame. Store its exclusive end as last frame + 1. Changing side, mode or audio focus preserves the cursor and marks. Escape returns to the shot. |
| Primary actions | ⌘↩ runs the current screen's primary action. When a quote/confirmation is required it opens that decision. Renting or approving a more expensive swap has no keyboard shortcut that bypasses price approval. Route playback/mark keys only when the viewer has focus. Text fields keep editing keys. |

The Go menu derives training keys from raw values and currently binds ⌘0 to Shots.
The planning viewport already yields playback keys when editing text.
`ConceptStudioApp.swift:119–135`, `Shots/Workspace/ShotsWorkspaceView.swift:41–46`,
`app/DESIGN.md:97–103`, `app/docs/PRODUCTION-DESIGN.md:65–68`.

Keep the light work surface and dark film-back frame. Use a dark viewing surface only for
Take review and the Scene viewer. Use orange for primary action, selection and the
grease-pencil mark; give the chosen take a text/accessibility label as well. Use pink
with words for attention. Keep one primary action, screen context and an always-visible
compute line including Stop while billing. Check meaningful focus order, VoiceOver status,
the minimum window and the default size during each slice's screen walkthrough.
`app/DESIGN.md:20–44`, `app/docs/PRODUCTION-DESIGN.md:17–22`, `app/PRODUCT.md:164–169`.

## Open owner decisions

1. **How should existing folders bring production material across?** *Decided by the owner, 2026-12-06: no import: production projects start fresh; old folders keep opening as adapter journeys.* Keeping the dataset
   in place and offering a selective copy preserves CLI use, independent editing and the
   original evidence. It costs disk space and asks the user to choose a destination and
   resolve ambiguous footage. Creating a production sibling automatically is faster for
   a one-project user, but can duplicate large media the user never wanted and cannot
   determine which scene an old render belongs to. I recommend the explicit copy, with
   a preview of its size, collisions and incomplete receipts. Every original folder still
   opens as an adapter journey.
2. **When should one-pod Compute ship?** *Decided by the owner, 2026-12-05: the recommendation (explicit swaps in P2, combined image in P6).* Explicitly swapping the currently supported
   images delivers one spending policy and a mixed queue earlier. It costs boot time and
   may add retained-storage charges. Waiting for a combined image avoids intermediate
   swaps, but makes the shell's paid workflows depend on packaging trainers, ComfyUI and
   their dependencies together. I recommend shipping the quoted, provider-confirmed swap
   in P2 and proving the combined image in P6. Both options enforce one billing pod at
   a time.
3. **Should the pod kit advance its H3Forge pin for masked repairs?** *Decided by the owner, 2026-12-05: the recommendation (qualify a candidate revision, then bring that exact pin change to the owner for approval before it reaches the pod kit).* Advancing to a
   specific tested revision enables masked interval renoise and region repair but can
   change behavior of graphs already used for production. Keeping the current pin preserves
   that known runtime and delays these repairs; independently supported finishing can
   proceed. I recommend qualifying the candidate with the existing Clip and Long take plus
   a masked interval comparison, recording the old and candidate revisions, and asking
   the owner to approve that exact pin change before it reaches the pod kit.
   *Found 2026-12-07:* the kit's boot script already moves H3Forge to `3179e04`, which
   contains the renoise nodes; P4.5 imports that revision, so pods keep the runtime they
   have today.
4. **Where does the render node code live?** *Decided by the owner, 2026-12-07: "So we need
   to port all relevant code from both H3 Forge and Prime Studios to our concept studio
   repository", then "Yes, one home" to making this repository the only place that code
   changes.* The originals are frozen with a pointer here. Delivered by P4.5.
