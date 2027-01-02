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
| 2 | Opening screen | In review | 2027-01-06 | Offscreen pictures cover first launch and a returning user at two window sizes, light and dark. In a signed build open City Lights from the first launch, quit, reopen and use Continue. Then confirm a film in iCloud and a moved folder still show a tile. |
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
- Cmd+Z on a shot page takes back the latest shot change or take choice. One saved history per film replaces this in the [next release](#film-and-agents-release).
- The Cockpit writer's reference sections use the chosen writer. This needs the next Cockpit release. No image was built.

The hand checks of Cmd+Z and the narrow window are in the [release list](#before-the-release).

## Setup and models release

Merged, not released. None of it has run on a real account, a rented computer or a live model.

- **Setup** ([#444](https://github.com/RationallyPrime/concept-studio/pull/444)). Review by 2027-01-04. RunPod connects with a code sent by email or with a pasted key. When every worker place is taken, Studio rests one of its own idle queues. A plain H3 take needs no Hugging Face token once its model is open, and Studio shows MiniMax's licence before first use. Checked: offline tests with stand-in servers. Remaining: steps 3 and 4 below. While the five H3 repositories are gated, setup still asks for a token.
- **Models** ([#443](https://github.com/RationallyPrime/concept-studio/pull/443), [#449](https://github.com/RationallyPrime/concept-studio/pull/449)). Review by 2027-01-05. **Settings → Models** lists every job with its model and paying account, a size setting and a choice per job, from one [list](app/Sources/ConceptCore/Resources/ModelList.json) of our picks. Grok and Muse have their own accounts. Claude, GPT and Grok models and the Vercel gateway get a clip as still frames without sound. Choices saved by 1.0 to 1.3 are not carried over, and someone upgrading without an OpenRouter key can see OpenRouter as the account until they choose. Checked: offline fixtures for choices, project switching, plan and key separation, and the request and frames sent to each account; offscreen renders. Remaining: steps 5 and 6.
- **Training and stop times** ([#450](https://github.com/RationallyPrime/concept-studio/pull/450)). Review by 2027-01-08. Studio asks what an adapter is for before it picks a training model. It shows, before renting, when RunPod will stop the GPU and the most that can cost, and moves that time later while work needs it. Checked: offline tests with a stand-in RunPod, including slow runs and refused changes; offscreen renders. Remaining: step 2, and time one short H3 Image training run.
- **H3 Image adapters in pictures** ([#448](https://github.com/RationallyPrime/concept-studio/pull/448)). Review by 2027-01-05. Switched off: Studio can train and import these adapters but says its pictures can't use them yet. Checked: offline fixtures for import, both graph checks, refusals and a declined private upload; the sheet drawn offscreen. No image was built and nothing was rendered. Remaining: step 1.
- **Failures, help, notifications and AI plans** ([#447](https://github.com/RationallyPrime/concept-studio/pull/447)). Review by 2027-01-05. Known failures say what happened, what it cost when known and what to do. Screens have a Help control that opens the manual at their heading. Studio notifies when long work ends or needs you. Setup asks about AI plans before it offers a paid key, with [amounts](app/Sources/ConceptStudio/Feedback/AIPlans.swift) read on 31 December 2026. Checked: offline tests and offscreen renders. Remaining: step 6. Messages not yet seen live may show as unknown.
- **Shot limits without a reason are gone** ([#455](https://github.com/RationallyPrime/concept-studio/pull/455)). In a pull request. Review by 2027-01-06. Text only works for H3 and sends each description, which also makes Full scene usable with a cast. H3 prompts have no length limit. A scene change no longer blocks a shot that uses the Blockout draft. Two visible reveals are enough to compare. Perform line accepts LTX takes. Long RTX PRO 6000 takes get the time their size needs, where all stopped at 15 minutes. A queue that is still waking gets the job again for up to 90 seconds. Changing a queue's idle time or adding workers no longer blocks a render. Checked with offline tests and one paid take sent directly, not from the app: 20 seconds at 1 MP and 30 steps ran 1,346 seconds on the RTX PRO 6000 for $1.38, under the raised limit. Its queue had just been woken, refused five sends and accepted the sixth after 27 seconds. Remaining: one long take sent from the app, a lip-sync on an LTX take, and a Full scene take with a cast.
- **Memory decides which H3 shots use the cheaper card** ([#453](https://github.com/RationallyPrime/concept-studio/pull/453)). In a pull request. Review by 2027-01-05. Automatic sends an H3 shot to the RTX 5090 when [its expected memory fits](pod/render/H3-GPU-SELECTION.md#the-rule-studio-uses). The separate limits on size, length, speed, steps, picture count and prompt length are gone. RefPacks are no longer required, and voices work. Shots without RefPacks now use Singularity Ref2VA V2 INT8 there in place of the FL2VA model. When a shot still needs the RTX PRO 6000, the review says why. Checked: offline tests and [six takes on the RTX 5090](pod/render/NATIVE-H3-INT8.md#five-seconds-at-1-mp--1-january-2027), sent directly and not from the app. Warm five-second takes at 1 MP without RefPacks took 159 s at 30 steps and 70 s with Pika Flex. Remaining: send one from the app. If a take runs out of memory, record it and correct the rule.
- **Faster H3 takes on the RTX 5090** ([#457](https://github.com/RationallyPrime/concept-studio/pull/457)). In a pull request. Review by 2027-01-06. Every full take still runs 30 steps at the chosen size. Twelve of them reuse what the middle of the model added on the last complete step, models stay in the worker's memory between takes, and the movie is encoded while it decodes. At 1 MP without RefPacks, a warm five-second take went from about 140 to 88 seconds. The render review leads with the expected cost, and a stuck take stops after minutes instead of half an hour. Studio moves its own RTX 5090 and 4090 queues to the new worker. RunPod hands each piece of a movie over once, so a lost reply lost the take. These workers keep their last three takes and send one again when Studio asks. The RTX PRO 6000, LTX, Cockpit and repair workers still need that change. Checked: [matched takes](pod/render/NATIVE-H3-INT8.md#reusing-the-middle-blocks--1-january-2027) of 5, 10 and 15 seconds, the 5 and 10 second pairs compared by the owner, a five second shot with six RefPack pictures, a movie sent again after a cut reply on the published worker, and offline tests. Remaining: the owner's look at the 15 second pair, a take rendered from Studio itself, and keeping a latent on the RTX 5090.
- **Behaviour that contradicted its own screen** ([#456](https://github.com/RationallyPrime/concept-studio/pull/456)). In a pull request. Review by 2027-01-06. A RefPack is built with the text you wrote, and the captioner writes only when the field is empty or you ask. Finishing, refinement and Pixel 2× use the take you selected, chosen or not. **Add sound…** works on any complete 24 fps take with at most one soundtrack. A replacement line can be shorter than its marks. H3 Image starts on the open shot and in the film's shape, with the five shapes films have. New caption projects start in the H3 still-image format. Voice casting asks for the provider the voice needs. Prompts for a sequence are written side by side. Checked: offline tests, including silence after a short line, finishing a take that was never chosen and the order of a prepared sequence. Remaining: look at the changed screens in a signed build, mix sound into a real H3 take, send one short line to the worker, prepare a sequence with a live model, and make one 21:9 and one 4:3 picture.

The [manual](app/docs/manual/Manual.md) and [privacy notice](PRIVACY.md) now describe this merged work. The notice is version 3, so Studio shows **Before you start** again. Checked: the manual's labels and links against the source, and the privacy statements against the code by reading it. The screenshots are made when Help is built and have not been made or looked at for this change.

### Before the release

1. Build `still-serverless` from [production.hcl](pod/images/production.hcl), replace its digest and turn on `stillWorkerLoadsAdapters` in [ServerlessRenderRoute](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift). Make two test pictures: one with a private adapter, then the same request at strength 0, sent by hand because the app picks new seeds. Each costs at most $0.67 plus startup and idle time. Then change the sentences in the manual and privacy notice that say pictures can't use adapters.
2. On one short real rental, read RunPod's stop time back, move it once and let RunPod stop the GPU with Studio closed.
3. On a real account, connect with an emailed RunPod code, check what that key can do, and fill the worker places until an idle queue rests and later wakes.
4. Render one plain H3 take on a Mac with no Hugging Face token. This needs the five H3 repositories open, which was to wait for a released build that shows the licence. Decide the order first.
5. Make one live request at each lab (Claude, GPT, Gemini, Grok and Muse): a caption, a shot prompt and a clip.
6. In a signed build, try by hand a real notification and its click, Help on each screen, Cmd+Z, voice casting in a narrow window and the Models menu.
7. Watch a first-time user go from download to a first take on a clean Mac.
8. Once the version number is decided, replace **What's new in 1.3** in the manual with this release and link to the new headings.

## Film and agents release

In pull requests, not released.

- **Safe saving and one Undo per film** ([#460](https://github.com/RationallyPrime/concept-studio/pull/460)). In a pull request. Review by 2027-01-09. Shot text, Blockout scenes, cuts, World entries, script links and captions each have a version, and a save over something newer is refused with the current text. When that happens to words in the open window, it shows both and the person chooses. Each film has one Undo for the person and a connected AI app, kept in the film's folder, so it is there after quitting. The menu names the change and a message says where it was. It replaces the separate histories of Blockout, Edit and the shot page. Undo drops a step that would bring back something deleted, such as a voice recording. Studio no longer opens or saves a film file through a link that leads out of the film’s folder. Checked: offline tests with two writers, a lock held by another process, an interrupted save, a damaged history, a film in 1.3's format, a change of two files whose second save is refused, and the shot page, Edit and Cast & World drawn offscreen, including a RefPack rebuild after the person kept the saved text. Remaining: in a signed build, try Cmd+Z by hand while typing and after quitting, and change one shot from a connected app while its page is open. New connector tools that write shot text, script links, descriptions and captions are separate work.
- **What a button tells a model** ([#458](https://github.com/RationallyPrime/concept-studio/pull/458)). In a pull request. Review by 2027-01-09. **Check shot wording** now compares a shot with the shots on either side, its cast, the scene's wardrobe and the linked script passages, so a coat that changes between two shots is reported with both texts quoted and the other shot named. It works without references. The [model list](app/Sources/ConceptCore/Resources/ModelList.json) says which facts it reads and how much fits, 40,000 characters, and the screen names anything left out. Studio asks once for each film before any of it goes to an AI lab, keeps the answer on that Mac, and lets you change it under **Settings → Models**. Checked: offline tests with a stand-in lab. Remaining: one check with a live model, the question and the button seen in a signed build, and the seven other film buttons, which pass the question but still gather their own facts.

## City Lights manual and sample files

Status for 2026-12-31. The [1.3 manual](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-User-Manual.pdf), four City Lights checkpoints, Nora’s source pictures and the [notarised companion disk image](https://github.com/RationallyPrime/concept-studio/releases/download/v1.3.0/ConceptStudio-1.3-City-Lights.dmg) are release assets. The original app and update feed are unchanged. [Lanternfall](https://huggingface.co/datasets/RationallyPrime/Lanternfall-World) is a separate World.

Reader corrections in review for the next build, due 2027-01-08. The [manual](app/docs/manual/Manual.md) distinguishes the finished bus rehearsal from an empty set and starts the connector exercise from a fresh edit. Both local PDF variants kept the numbering across Figure 27, all 27 chapter destinations and all 30 figures. The public files and installed Help still contain the earlier text.

For the next build, review by 2027-01-08. Generate Help, the printable PDF and exercises together. Check the same production ID from rehearsal to screening, two complete 24 fps exports of 496 and 472 frames, and all screen-help links. Local 1.3 checks passed for the native captures, both exports, linked screenplay, 28 Help destinations and mounted companion image. Check the integrated bundle on the next signed build. No paid jobs are part of this exercise.

## Current documentation change

The 1.3 candidate moves the engineering map to [agent instructions](AGENTS.md#code-and-test-map), puts worked CLI examples in the [manual](app/docs/manual/Manual.md#optional-appendix-for-terminal-users), consolidates command help, maps source ownership to tests and removes 32 superseded plans and handoffs after review. [ConceptCore invariants](app/docs/CORE-SPEC.md) replace the implementation narrative. The [City Lights integration test](app/Tests/ConceptStudioTests/CityLightsManualChecksTests.swift) checks that a preview preserves the original cut and that accepting a take and trimming one placement survive reopening. Local checks cover a 284-frame edit. The [packaging check](scripts/tests/test-build-app.sh) passed locally for updater, plain release and debug variants. It verifies the bundled screenplay, connector version and launcher permission on the updater build. The ConceptStudio skill now owns release and recovery steps. Connector setup stays in the [manual](app/docs/manual/Manual.md#connect-an-ai-app). Signed installation, external clients and paid workers require separate verification.
