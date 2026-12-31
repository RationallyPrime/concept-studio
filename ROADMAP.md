# ConceptStudio roadmap

For the maintainer prioritising work and the contributor responsible for the next check.
[Published builds](https://github.com/RationallyPrime/concept-studio/releases) · [Mac verification](app/docs/APP-STATUS.md) · [Worker verification](pod/docs/POD-STATUS.md) · [Decisions](docs/ADR-LOG.md)

Each open item requires a status, a deadline for the next decision and a verifiable outcome.
Dates below are proposed review deadlines in UTC. They do not promise a release or authorise spending.
Before a deadline, record the result, close the item or give the reason for deferral and a new date.
Track implementation details in the relevant issue. Link evidence once. See the [same-PR rule](AGENTS.md).

## Release checks

| Priority | Work | Status | Review by | Acceptance |
| --- | --- | --- | --- | --- |
| 1 | Documentation and CLI | Local changes | 2026-12-31 | Check both help commands, caption fixture and the City Lights choice, trim and export against the candidate. Confirm correct script and figures in the ZIP and Help. |
| 1 | Mac distribution | Needs live check | 2027-01-04 | On a clean Mac test first launch, opening a second folder through Finder and the Dock, CLI folder access, a signed upgrade and recovery of recent projects. |
| 1 | Cost and recovery | Needs live check | 2027-01-04 | On an independently configured account verify a priced take, collection after reconnect and separate training controls. Verify pending output and watchdog behaviour before a storage stop. |
| 1 | Pages | Disabled | 2027-01-04 | After approval, serve only the [released manual](.github/workflows/manual-pages.yml), test the ZIP and illustrations, then link it from the README. |
| 2 | Agent access | Needs client check | 2027-01-06 | Connect an external client, inspect a saved cut, trim one placement, reject a stale revision, undo in Studio and export. Confirm the connector cannot submit paid jobs. |
| 2 | Screenplay and practice film | Needs user check | 2027-01-06 | Link the second CLICK in City Lights, edit the script, verify ambiguous links and compare script coverage with the exported cut. |
| 2 | Production sample | Pending | 2027-01-08 | [Reconcile World bindings](docs/lanternfall-world-check.md). Open a self-contained sample offline, choose an alternate take and export it without access to the author’s accounts. |

## Rendering and editing

| Work | Status | Review by | Next decision |
| --- | --- | --- | --- |
| H3 sequence continuity | Needs screening | 2027-01-08 | Check the same wardrobe, set, movement and sound on both sides of each window boundary. Compare an approved reference and the delivered frames. |
| Full scene, ReFrame and recorded speech | Partial screening | 2027-01-08 | Check [existing results](app/docs/SOLAR-RENDERER.md) against KRA-1584 and KRA-1555. Test a two-person handoff, the untouched actor, lip timing, sound and reopening the saved repair. |
| LTX guidance and identity | Partial screening | 2027-01-08 | Reconcile KRA-1597 with the [queue results](app/docs/SERVERLESS-RENDER.md#screening-the-render-queues). Separate proof of adapter loading from identity retention. Compare layout, depth and pose against the rehearsal. |
| Performance and cost | Pending | 2027-01-12 | Use [matched jobs](app/docs/BLACKWELL-RUNTIME.md). Separate cold and warm time, memory, quality, accepted footage and final cost. |
| Training results | Pending | 2027-01-12 | Verify a second concept, checkpoint selection and retrieval. Compare the same prompt and seed with and without the chosen adapter. |
| Blender interchange | Outbound only | 2027-01-15 | Decide the return format. Round-trip a camera move and a hand touching a marked window. Check camera, frame timing, scale and contact. |
| Advanced controls | Decision needed | 2027-01-15 | Compare an exported Cockpit job with Setup. Account for seeds, dimensions, prompt sections, guide timing, adapters, refinement and sound before retiring any controls. |
| Finishing and restoration | Pending | 2027-01-15 | Review the existing restoration and HDR issues. Require a preserved source, matched comparison and explicit delivery format before accepting a route. |

## Proposals awaiting triage

Each row requires a decision to schedule, defer with a date, or close. A proposal does not imply implementation.

| Area | Status | Review by | Test of value |
| --- | --- | --- | --- |
| Export exclusions | Gap identified | 2027-01-05 | Import an external Blockout project with a rehearsal prop marked to skip export. Keep the prop visible in rehearsal and out of exported guides. |
| VoiceOver | Gap identified | 2027-01-05 | Selecting a movement mark in the viewport should announce the actor, time and gait or camera time. Compare with the timeline label. |
| Photo blocking and depth | Proposed | 2027-01-19 | Review suggested blocking from a photograph. A subject passing behind a table should preserve occlusion, foot contact and shadow. |
| Performed moves and timing | Proposed | 2027-01-19 | Record editable camera or actor marks during playback. Hold one subject while the camera moves. |
| Set and camera exchange | Proposed | 2027-01-19 | Transfer calibrated stills, camera poses and intrinsics with a shot. Recreate the framing and check an overhead blocking diagram. |
| Rig and attachment | Proposed | 2027-01-22 | Keep a rider attached to a banking creature in the viewport and every guide. |
| Shot export | Proposed | 2027-01-22 | Preserve cut boundaries and per-beat guides. Load timing, guides and prompt into an existing ComfyUI graph without replacing unrelated nodes. |
| LTX checkpoint selection | Proposed | 2027-01-22 | Distinguish the base transformer from an identity adapter and reproduce the selection after reopening. |
| Training media | Proposed | 2027-01-26 | Import a Google Photos selection for one concept, then review assignments before saving. |
| Captioning | Proposed | 2027-01-26 | Assess Gemini batch jobs and managed Serverless vLLM separately. Preserve per-item failures and human edits. Confirm costs before starting. |

## Shorter setup

- RunPod by email, worker places and plain H3 takes without Hugging Face are implemented and pass offline tests with stand-in servers. Nothing is released. Review by 2027-01-04. On a real account, connect with an emailed code, check what that key can do, fill the worker limit and confirm that an idle queue at zero wakes for its next job. After the release that shows MiniMax's licence in the app, open the five gated H3 repositories, then render a plain take on a Mac with no Hugging Face token. Until they are open, setup still asks for a token.

## 1.3 integration

- [Gemini defaults](https://github.com/RationallyPrime/concept-studio/pull/442) use Helium for new setups. Request fixtures passed. Saved models and voice casting retain their selections. A live caption needs separate verification.
- [Publishing privacy](https://github.com/RationallyPrime/concept-studio/pull/439) starts private when Adult content is enabled. Verify the dataset and model choices independently on reopen. The publishing tests now run in the serial H.264 group. The [remaining parallel tests](https://github.com/RationallyPrime/concept-studio/actions/runs/52879977961) crashed with signal 10 on a cached build. A clean local build passed 1,367 tests in that group. The [clean build](https://github.com/RationallyPrime/concept-studio/actions/runs/52881477335) passed after restricting Swift build reuse to matching test sources. The crash cause is unconfirmed. Live public upload remains untested.
- [Take files and Review keys](https://github.com/RationallyPrime/concept-studio/pull/438) are on main. The demo verified arrow navigation and caption cursor behaviour. Screens were inspected. Opening a file in Finder remains a manual check.
- [Cockpit writer](https://github.com/RationallyPrime/concept-studio/pull/440) defaults to Grok 4.7 on the user's ComfyUI server. Existing choices persist. The sample picker and offline tests passed. The OpenRouter list and live writing need a separate check. Serverless retains its own prompt model.

## Faults found after 1.3

[Merged](https://github.com/RationallyPrime/concept-studio/pull/445), not released. Decide by 2027-01-08. Checked with offline tests only, except where noted. The release, plain and debug packaging test passed locally.

- Staging a scene from a sentence sends a reply shape that strict structured output accepts. A live request to each language model lab remains.
- The Claude connector package takes its tool list from the app, so the screenplay tool is listed. Installing the package in Claude remains.
- Cmd+Z brings back text replaced by **Write with captioner** or **Write LTX prompt**.
- Voice casting fits a narrow window and hides the Cast & World list there. Checked on offscreen renders.
- Cmd+Z on a shot page takes back the latest shot change or take choice. It no longer reaches steps taken in Blockout or Edit, which are undone there. After a cut changes elsewhere, it passes over a take choice it can no longer take back and does not stick. One saved history per film is not built.
- The Cockpit writer's reference sections use the chosen writer. This needs the next Cockpit release. No image was built.

Remaining before release: try the Cmd+Z and narrow window changes by hand in a signed build.

## Setup and models release

- **Model list.** Status: merged, not released. Review by 2027-01-05. One [list](app/Sources/ConceptCore/Resources/ModelList.json) names our model for each job at Claude, GPT, Gemini, Grok and Muse, and says how to ask each to think and what it takes in. It ships inside the app, so each model arrives with the code that asks it. Model settings saved by 1.0 to 1.3 are not carried over, so everyone starts on our picks. Started projects keep their model, also when opened from another project. A new project stays on a ChatGPT plan that is signed out and asks for the sign-in. Checked: offline fixtures for choosing, switching projects, a size change after captioning starts, plan and key separation, and the request sent to each lab. Remaining: a live request at each of the five labs with one caption and one shot prompt, and the menu, the size setting and the Grok and Muse accounts.
- **Start of training and stop times.** Status: merged, not released. Review by 2027-01-08. Studio asks what an adapter is for before it picks a training model: a film leads to MiniMax H3, still pictures to MiniMax H3 Image. RunPod stops every GPU that Studio rents at a set time, also with Studio closed. Studio shows that time and the most the rental can cost before renting, and moves it later while work needs it. Training pictures go straight from the Mac to the rented GPU unless someone chooses to publish them. Checked: offline tests with a stand-in RunPod for the arithmetic, the requests, slow runs and refused changes, and offscreen renders of the screens. Remaining before release: on one real rental, read the stop time back, move it once and let RunPod stop the GPU with Studio closed. Train one short H3 Image run and time it.
- **H3 Image adapters in pictures.** Status: merged, not released, and switched off until the picture worker is rebuilt. Review by 2027-01-05. **Cast & World → H3 Image…** can use adapters trained on H3 Image, with a strength for each. Studio reads an adapter's base model from the file or its Hugging Face page, and refuses one for another model or one that would load only in part. The [worker](pod/scripts/still_serverless.py) checks again before it starts. Each picture keeps the adapter's commit, digest and strength, and **Make again…** reuses them. While the switch is off, Studio says these adapters can't be used in its pictures yet and offers no **Use in** button for them. Checked: offline fixtures for import, both graph checks, refusals, a private upload that is declined, and the sheet drawn offscreen. No image was built and nothing was rendered. Remaining: build `still-serverless` from [production.hcl](pod/images/production.hcl), replace its digest and turn on `stillWorkerLoadsAdapters` (and correct the manual’s sentence under **Run the training job**) in [ServerlessRenderRoute](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift), then make one picture with a private adapter and send the same request again at strength 0. The app always picks new seeds, so the second goes by hand. Each run costs at most $0.67 plus startup and idle time.
- **Models menu.** Status: merged, not released. Review by 2027-01-05. **Settings → Models** lists every job a model does, the model it uses and the account that pays, with one size setting (Medium by default) and a choice per job. It replaces the Prompt model setting: a model chosen for captioning answers no other job, and the main account is its own setting that opening a project does not change. Grok and Muse have their own accounts. Claude, GPT and Grok keys and the Vercel gateway now get a clip as still frames without sound. Checked: offline fixtures for per-job choices, plan and key separation, the frames sent to each account, and the Grok and Muse model lists; offscreen renders at narrow and wide widths. Remaining: a signed build tried by hand, and a live connection test, caption and clip with a Grok, a Muse and a Claude key.
- **Failures, help, notifications and AI plans.** Status: merged, not released. Review by 2027-01-05. Known failures from the model services, RunPod, Hugging Face, the render workers and training come from one [table](app/Sources/ConceptStudio/Feedback/FailureTable.swift): what happened, what it cost when that is known, and what to do, with the original text under Details. Unknown failures say so. Each main screen has a Help control that opens the bundled manual at its heading. Studio notifies when long work ends or needs you while it isn't in front, and can be told not to. Setup asks which AI plans you pay for before it offers a paid model key, with [amounts and claim pages](app/Sources/ConceptStudio/Feedback/AIPlans.swift) read on the labs' own pages on 31 December 2026. Checked: offline tests and offscreen renders. Remaining: in an assembled app, Help opening at each heading, the permission prompt, a real notification and its click; provider and worker messages not yet seen live may show as unknown.

## City Lights manual and sample files

Status for 2026-12-31. The [1.3 manual](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-User-Manual.pdf), four City Lights checkpoints, Nora’s source pictures and the [notarised companion disk image](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-City-Lights.dmg) are release assets. The original app and update feed are unchanged. [Lanternfall](https://huggingface.co/datasets/RationallyPrime/Lanternfall-World) is a separate World.

Reader corrections in review for the next build, due 2027-01-08. The [manual](app/docs/manual/Manual.md) distinguishes the finished bus rehearsal from an empty set and starts the connector exercise from a fresh edit. Both local PDF variants kept the numbering across Figure 27, all 27 chapter destinations and all 30 figures. The public files and installed Help still contain the earlier text.

For the next build, review by 2027-01-08. Generate Help, the printable PDF and exercises together. Check the same production ID from rehearsal to screening, two complete 24 fps exports of 496 and 472 frames, and all screen-help links. Local 1.3 checks passed for the native captures, both exports, linked screenplay, 28 Help destinations and mounted companion image. Check the integrated bundle on the next signed build. No paid jobs are part of this exercise.

## Current documentation change

The 1.3 candidate moves the engineering map to [agent instructions](AGENTS.md#code-and-test-map), puts worked CLI examples in the [manual](app/docs/manual/Manual.md#optional-appendix-for-terminal-users), consolidates command help, maps source ownership to tests and removes 32 superseded plans and handoffs after review. [ConceptCore invariants](app/docs/CORE-SPEC.md) replace the implementation narrative. The [City Lights integration test](app/Tests/ConceptStudioTests/CityLightsManualChecksTests.swift) checks that a preview preserves the original cut and that accepting a take and trimming one placement survive reopening. Local checks cover a 284-frame edit. The [packaging check](scripts/tests/test-build-app.sh) passed locally for updater, plain release and debug variants. It verifies the bundled screenplay, connector version and launcher permission on the updater build. The ConceptStudio skill now owns release and recovery steps. Connector setup stays in the [manual](app/docs/manual/Manual.md#connect-an-ai-app). Signed installation, external clients and paid workers require separate verification.
