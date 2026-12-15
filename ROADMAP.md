![The Reykjavík Festival of Impossible Shots. A dragon and its rider fly over Hallgrímskirkja. Two coffees are getting cold.](docs/images/impossible-shots.svg)

# ConceptStudio · The Reykjavík Festival of Impossible Shots

*Midnight programme · 12 December 2026 · Admission is free. The GPU has other ideas.*

> A man walks into a kitchen. A woman stops stirring her coffee.<br>
> Apparently we need a film studio for this.

This is the roadmap. Each film starts with something a director should be able to ask for. **The screening test** is what we'd have to see or hear to take it off the programme. The reel numbers are for finding a film. The running order below is the production plan. Anyone on the crew can pitch a film.

[Running order](#running-order) · [Opening night](#opening-night) · [The main competition](#the-main-competition) · [Shorts](#shorts) · [The projection booth](#the-projection-booth) · [Submit a film](#submit-a-film)

## Running order

Three crews work in parallel. Read down a column for the order of work. A crew can move on when its own screening test passes. If another crew owes it a piece, test the rest with a fixture and keep the live screening on the bill.

| Call | Filmmaking | Training and references | Distribution and infrastructure |
| --- | --- | --- | --- |
| 1 | [H3 Image with existing RefPacks](#05--the-photograph-before-the-film) | [Automatic private RefPack publication](#before-the-guest-list-goes-online) | [Fresh-account acceptance](#the-projection-booth) |
| 2 | [Serverless repair and finishing](#06--the-hand-was-fine-on-the-pod) | [Reference-conditioned Ref2VA training](#02--whose-bloody-legs-are-these) | [Serverless latency and cost](#07--we-have-got-to-stop-meeting-like-this) |
| 3 | [Natural-language take revision](#03--i-liked-take-four) | [Live checkpoint contact sheets](#postcards-from-step-500) | [Signed update acceptance](#the-projection-booth) |
| 4 | [Project-aware directing assistant](#08--the-director-has-entered-the-chat) | [AI-assisted checkpoint selection](#postcards-from-step-500) | [Private beta](#the-projection-booth) |
| 5 | [LTX-2.5 rendering](#shorts) | [Reference-transfer quality evaluation](#02--whose-bloody-legs-are-these) | [Public filmmaking release](#the-projection-booth) |

**First joint screening** · On a clean Mac, a filmmaker builds a person, an outfit and a room, approves a photograph and brings it to life. One private upload per new RefPack. Watch the film, reopen the project, then check the bill.

## Opening night

### 01 · For the Love of God, Stop Stirring
*The Kitchen · 14-second comparison + 5-second encore · Rough cut*

**INT. KITCHEN — MORNING**

She stirs. At one second he appears behind her. At four seconds the spoon stops. At five, cut to him.

Play it twice. In the first version the camera is close enough to hide the door. In the second, we get three seconds to wonder whether she knows he's there. Use the same sound and the same two seconds of him waiting.

We got the reveal. She kept stirring. The edit held her hand and cup still for a second and cut the clinking. The longer take grew diagonal stripes and she slid the second cup about five seconds late. The pose guide showed the actors. It had no spoon. A new ending anchored to the last wide frame finally kept the same table and chair as she slid the cup. We still owe the original performance its four-second stop.

- **In review** · [Shared blocking, seated poses, cup actions and photographed camera crops](https://github.com/RationallyPrime/concept-studio/pull/208).
- **Next** · Put rehearsal and raw take on one clock. Let the director see which marks reached the model. Test a guide that actually carries hand–prop contact. Investigate the grid separately using the original 362-frame shot.
- **Screening test** · Scrub both cameras at 1 s and 4 s. Play the raw takes beside the rehearsal. Measure the entrance, spoon and sound against the marks. Show any repair. For the encore, she slides the other cup towards the empty chair without looking round.

**Then put it in the installer.** Give a first-time filmmaker a cleared copy with the rehearsal and saved takes. From a clean Mac, move the camera until we discover him exactly when she does. No account or rental needed to try that.

## The main competition

### 02 · Whose Bloody Legs Are These?
*Wardrobe · Ref2VA training · Research*

> “I wanted his jacket. I was quite happy with my own legs.”

A customer gives us a portrait and a full-length photograph. The shop gives us a suit on a different man. Keep the customer's face, shoulders, chest and limb proportions. Borrow the cut, cloth, buttons and shoes.

**The trick is in the catalogue shoot.** Photograph three differently built people in neutral clothes and then each in the same looks. For one example, supply A in neutral clothes and B in the windowpane suit. The answer is a real photograph or clip of A in that suit. Swap roles. With three wearers, each can borrow from the other two. That's six pairings per look and setup. Keep additional people and suits out of training for the exam.

**What we need to build**

1. Train a reusable LoRA on the pruned H3 **Ref2VA** video checkpoint. The [current H3 training recipe](pod/scripts/h3_recipe.py) selects pruned FL2VA. Use the [Ref2VA trainer already in the pinned AI Toolkit](https://github.com/ostris/ai-toolkit/blob/5b1670a5b8c411e71c6d32a704e873dee4e74a9f/extensions_built_in/diffusion_models/minimax_h3/minimax_h3.py#L1170-L1325).
2. Let one training example contain several conditioning groups and a separate target still or clip. Keep the target out of the reference inputs. Start with person and outfit.
3. Carry the same group roles, picture numbering, descriptions and prompt conventions from [shot authoring](app/Sources/ShotsMedia/ShotPromptReferences.swift) into training. Inspect a real example in the trainer and renderer side by side.
4. Compare the same references, action and seeds with the LoRA off and on. Change just the catalogue wearer. Then change just the customer.

**Screening test** · On unseen people and suits, a blind viewer can pick the right customer and the right suit from alternatives, even after a turn. Compare body proportions with the real dressed target and inspect the checks at the lapel frame by frame. Report losses as well as wins. Physical fit and size advice need their own measurements.

**Two possible sequels** · Test a performance LoRA for fastening a jacket, turning and checking a cuff. Test a textile LoRA separately against fine corduroy and windowpane checks in motion. Keep a plain fitting beside the fashion film so we can catch a flattering lie.

**Beyond the fitting room** · Try the same lesson with an actor, a costume and a room. Can the actor enter a new location without acquiring its previous occupant's hair?

### 03 · I Liked Take Four
*Director's notes · Proposed*

> “Keep the performance and the light. Fix her left hand, put her back in yesterday's coat and give him half a second to think before he answers.”

The app already has [region, span and dialogue repairs](app/Sources/ConceptStudio/Production/TakeRepair.swift). Give the language model the chosen take, the previous shot and the edit. Let it point to the hand, find the coat, and check for twelve spare frames before suggesting another render. Show the proposed changes, what stays untouched and the cost before committing.

**Screening test** · Approve the pause alone. Hear the extra beat. Compare the two cuts in sync, confirm the picture outside the change survives and return to the original take in one move.

### 04 · There Is Only One Ball
*One uninterrupted minute · Continuity test*

A man carries a ball in. A woman takes it and walks out. The camera follows her. For an added insult, do the handoff in the overlap between two generation windows.

H3 shots already run past fifteen seconds in overlapping windows. [Per-window cast selection](https://github.com/RationallyPrime/concept-studio/pull/192) is in. A previous comparison briefly produced a spare ball. Another version let her arrive with it. That alone doesn't tell us whether the model or the windowing caused it.

**Screening test** · Move the handoff into and out of an overlap. Keep the cast numbers stable. Both windows need everyone visible across the join. Watch hands, costume, lip sync and room tone through each boundary. Before spending, let the director inspect the exact tags, compiled text and reference token count for each window. [The automatic RefPack budget was deliberately removed](https://github.com/RationallyPrime/concept-studio/pull/206).

### 05 · The Photograph Before the Film
*Native H3 Image · Approved for development*

> “Put her in the green dress, standing beside the window. Let me see it before she moves.”

Pick a person, outfit and location in Cast & World. Use the same still-image RefPacks to make four photographs, edit the favourite, then choose that frame to open a video. Keep the original, the edit and the references together. Make H3 Image available alongside the [direct image providers](app/docs/IMAGE-GENERATION-PLAN.md).

**One asset, one publication** · Publish once to a private Hub dataset and use the same pinned source files for stills and video. Reuse their cached vision pixels and latents. The dedicated image model takes still entries and an image prompt with `subject_definitions` and `description`. Tell the director which motion or audio references belong to the video. Let them choose the stills to use. An approved frame can also start a video on its own.

**Screening test** · Eight still-image packs and nine scene bundles passed [H3 Image reference assembly](https://github.com/BExplains/ComfyUI-MiniMax-H3-RefPacks/blob/f8545be219187110c5bfad49b6b8f22a7aa76479/core.py#L239-L361) on CPU. Now generate the photographs and do the round trip from the app. Check identity, proportions, fabric and room layout in the photographs and again in motion. Verify the same file digests, zero repeat builds or uploads for unchanged packs, and a recorded time and cost for each operation.

### 06 · The Hand Was Fine on the Pod
*Serverless post-production · Main competition*

> “Fix those fingers. Leave the eyebrow alone. That took us eleven takes.”

[Repair](app/Sources/ConceptStudio/Production/TakeRepair.swift) and [finishing](app/Sources/ConceptStudio/Production/TakeFinishing.swift) exist on the pod route. The released serverless route returns one generated MP4. A custom worker produced a refined take in a separate trial. App-driven repair and finishing still need a live comparison.

Mark the hand and time span, replace a line of dialogue, refine the latent, upscale to 4K and interpolate to 48 or 60 fps. Quote each choice. The directing assistant should be able to request the very same operations. Bring the result home without asking the director to manage a rental.

**Screening test** · Run the same repair on a pod and a serverless worker. Compare the repaired hand and the untouched performance. For dialogue, check the picture and sound outside the line. Verify sync, cut boundaries, dimensions and frame rate on export. The original take is one move away. This gives *I Liked Take Four* something concrete to direct.

### 07 · We Have Got to Stop Meeting Like This
*The projectionist's competition entry · Serverless performance*

> “I have already downloaded this sixty-gigabyte model three times today.”

Show the expected wait and cost before submission. Time a new user's first render, an immediate repeat and a third after the worker count reaches zero. Use the same frozen take throughout. Check whether the weights were actually cached each time.

**Screening test** · Separate queue delay, worker startup, model loading, reference transfer, generation and download where measurable. Record the billed amount beside the estimate. Test one change at a time. Pick the fastest reliable configuration that preserves the result. A warm worker's best time makes a terrible promise to a first-time customer.

### 08 · The Director Has Entered the Chat
*Four rehearsals · Two paid takes*

> “You know that scene in the kitchen? Give me four alternatives where we discover him at different moments. Keep everything else as close as possible.”

The assistant reads the project's cast, locations, approved takes, rehearsal, cameras, timeline and available tools. It uses the same editing operations a director can use by hand. Show the four setups, the reveal frame in each, what can be reused, what changes and the estimated spend.

**Screening test** · Rehearse all four for free. Approve two. Get exactly two new takes and keep the original scene intact. A question about the scene must never start a render.

### 09 · Who Called Action?
*Native ConceptStudio CLI · Planned*

> “I picked take four on the Mac. Have the agent export my cut while I make coffee.”

Give filmmakers and agents a native Swift command line for the production the director opens on the Mac. The app and CLI share one implementation of project edits, validation, execution and billing. Both enforce the director’s limits on dedicated rentals and track serverless costs.

Retire the Python `concept-captioner` during consolidation. Restore terminal captioning and writing captions back to Hugging Face datasets through the shared native code afterward. Keep `podctl` and `shots-export` available.

**Screening test** · Choose take four in the app. Close it, inspect the shot from the terminal and export the cut. Reopen the project and compare the export with the director’s edit, frame for frame. Ask both interfaces for a retake that exceeds the dedicated rental limit. Both refuse it. Run a serverless take and check that both show the same single charge.

## Shorts

| Film | Where it stands | Screening test |
| --- | --- | --- |
| **The Extra in the Bathroom** | Proposed prompt check | A director attaches a location and accidentally writes a different room into the shot. Highlight the conflicting words and any unused reference in that beat. Let deliberate overrides stand. |
| **The Mannequin's Revenge** | [Media checks exist](app/Sources/ConceptStudio/RefPackMediaPrep.swift). [Mac image editing and generation](app/docs/IMAGE-GENERATION-PLAN.md). | From Cast & World, dress a neutral wearer, clean a plate and review the originals beside the edits. Carry the same action into shot frames, blockouts and training pictures. Warn about changed faces. Mark generated edits in the app and leave exported pixels clean. |
| **The Most Expensive Bad Haircut in Iceland** | Proposed quick test | Before committing to a long scene, quote and run a short preview with the actual cast and wardrobe. The director can catch the wrong face, coat or room and fix it once on the asset. |
| **A Second Opinion** | [LTX-2.5 render plan](app/docs/LTX-RENDER-PLAN.md) | Render a clip with sound, end frames and a character adapter trained on dev. Test likeness on distilled. Cut it beside H3 and export. A decision remains on where to choose the model. |
| **The Dragon Has Lost Its Passenger** | [Rig proposal](app/docs/shots/proposals/dragon-rig.md) | Bank a fifteen-metre dragon over Reykjavík. The rider stays on its back in the viewport and the exported guides. Check the silhouette from the street. |
| **Your Reference Isn't on the Guest List** | [Private publication in review](https://github.com/RationallyPrime/concept-studio/pull/212). The [render route](app/Sources/ConceptStudio/Production/HubTake.swift) resolves adapters and RefPack sources on the Hub. Small keyframes and pose clips can travel inline. | Build a local pack and render without visiting the Hub. Show what will leave the Mac, how many bytes and which private dataset. Offer manual publication too. Reuse the pinned files for H3 Image and video. |
| **Postcards from Step 500** | [Deferred sampling](app/docs/BETA-PLAN.md) has [a scheduling hook](app/Sources/ConceptStudio/GPU/GPUWorkspace+Training.swift). | Watch the same prompts at each save. Pick a checkpoint visually and stop the rental when the face arrives. [See the contact sheet below.](#postcards-from-step-500) |

### Before the guest list goes online

A visual RefPack can contain [recognisable RGB pictures](pod/scripts/build_reference_asset.py). Explain that before upload. Publish missing files automatically at render time to the signed-in user's private `conceptstudio-refpacks` dataset or publish ahead of time. Keep write access on the Mac. Pin the commit and SHA-256, reject a public destination, and check that the worker can read the assets and gated checkpoint before paid work.

### Postcards from Step 500

One row for the base model, then one per saved checkpoint. At a 500-step interval the first five rows after the base are 500, 1,000, 1,500, 2,000 and 2,500. Keep prompts, seeds and settings fixed down each column. Show real samples as they arrive, including gaps when one fails.

| Checkpoint | Neutral portrait | Profile | Unfamiliar setting | Difficult expression |
| --- | --- | --- | --- | --- |
| Base | Who turns up? | Which silhouette? | Does the room read? | Can the model do it? |
| 500, 1,000, … | When does the face arrive? | Does it survive the turn? | Has the training room followed us? | Still the same person? |

Let the vision assistant point to the first improvement and the first regression. It should be able to recommend step 2,000 because the training background intruded at 2,500 and show the two cells that changed its mind. The director chooses the checkpoint and when to stop. Reuse the sheet to judge garment transfer, architecture and object shape on unfamiliar subjects.

<details>
<summary><strong>Late submissions from the camera department</strong></summary>

- [Depth and contact shadows](app/docs/shots/proposals/depth-and-shadows.md) · Walk behind a table. Feet meet the floor and the depth pass agrees with the visible edges.
- [Shot forms](app/docs/shots/proposals/shot-forms.md) · Export an internal cut and a sequence of beats. Find the right guide on either side of every boundary.
- [ComfyUI editor export](app/docs/shots/proposals/comfyui-workflow-export.md) · Open a director's own graph with the shot's guides, timing and prompt in place. Leave the rest of the graph alone.

</details>

## The projection booth

*Things that have to work at two in the morning, when the director has gone to bed.*

| On the call sheet | Still owed |
| --- | --- |
| **One fresh Mac** | [Tester guidance](https://github.com/RationallyPrime/concept-studio/pull/209) has merged. [RefPack descriptions and voice binding](https://github.com/RationallyPrime/concept-studio/pull/210) are in review. Walk through a missing key, a gated model and an asset with both pictures and voice. Update the front page to show filmmaking alongside training. |
| **One sleeping Mac** | Run the [beta rental checks](app/docs/BETA-PLAN.md#b4--guard-checks-in-the-gpu-acceptance-session-s) on training and production images. Quit, disconnect, close the lid, extend a rental and hit a cap. Verify provider state and reopen the finished work. |
| **Two signed builds** | [Test the updater](app/docs/APP-STATUS.md) across an actual upgrade, including a cancelled quit during a rental. Verify projects, Keychain access, the reporting choice and first-use notices after relaunch. |
| **One cold queue** | [Both H3 routes have rendered](app/docs/SERVERLESS-RENDER.md). Repeat from the installed app with a new account setup. Compare a 20-second take on a pod and serverless with identical settings. Report queue, startup, execution, download and actual charge separately. Check 96 GB first, then measure smaller viable pools. |
| **One crash with an audience** | Verify the [beta reporting path](app/docs/BETA-PLAN.md) with a test crash. Check the symbolicated report, confirm that private project content stayed home and repeat with sharing disabled. Decide the public default before release. |
| **One very large RefPack** | [Serverless builds](app/docs/SERVERLESS-PLAN.md) and [Hub-backed renders](app/docs/SERVERLESS-RENDER.md) exist. Test an explicit private Hub transfer for build inputs beyond the inline cap. Verify byte parity and show what must remain local. |
| **One clean worker** | The native fitting tests loaded RES4LYF during worker startup. Establish which sampler choices the released worker can run unmodified. Offer `res_2s` with `beta57` reproducibly or flag the missing dependency before charging. |
| **One feed that answers** | On 12 December the latest public download was v0.7.0 and the update feed returned 404. Use the [release script](scripts/publish-release.sh) with the signing key and notary profile. Test the feed, signature and relaunch with two notarised builds. |
| **One stranger's account** | Check the gated training default, private pod boot kit and prompt writer downloads with an unrelated account. Train, render and recover the result. Make each default path work with that user's own access. Explain any remaining advanced prerequisites before rental. |
| **One credits reel** | Open the installed app and find the licence for each thing it carries: the updater, the ONNX runtime, the YAML parser and the face model. Record the owner's sign-off on the [terms and privacy wording](app/docs/BETA-PLAN.md) and confirm the contact address before the first invitation goes out. |
| **One green light that means it** | The beta audit saw five failures in thirty CI runs. Reproduce the navigation, edit-layout and watchdog failures. Fix the cause and keep the tests deterministic. Exercise the full app render lifecycle against a fake endpoint, including interruption and recovery. |
| **One honest programme note** | [The serverless build plan](app/docs/SERVERLESS-PLAN.md) still opens with “Nothing is built.” Reconcile [the decision log](docs/ADR-LOG.md), status pages and README with the release. Preserve the original decisions and record superseding ones. Update the relevant docs with each change. |

**What is already green** · Both the [RefPack worker](app/Sources/ConceptStudio/GPU/RunPodServerless.swift) and [render worker](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift) are pinned by SHA-256 digest. Keep that protection through upgrades. [Submission, rejection and configuration tests](app/Tests/ConceptStudioTests/RunPodServerlessTests.swift) and [worker tests](pod/scripts/tests/test_render_serverless.py) already exist. The missing scene is the [app](app/Sources/ConceptStudio/Compute/StudioSession+HubRender.swift) following a submitted job, cancelling it, collecting a movie or reconnecting after a lost response without paying twice.

**Private screening** · A small invited group installs the signed build, uses its own accounts, makes a first take and reports where it got stuck. **Public premiere** · Repeat on a clean Mac with the public installer, cleared sample, working update feed, current credits, privacy choice, account requirements, measured costs and honest limits. A release gets its date when the director approves it.

[Crew business · Open proposal for the Weave review loop](https://github.com/RationallyPrime/concept-studio/pull/183)

## Submit a film

Give it a title. Write the line a director would actually say. Tell us what happens today, then name the shot that would convince a sceptic. Link the existing plan or pull request if there is one. A short gets one row. Promote it when it earns the screen time.

Once the shot works, replace the pitch with a link to the result and the build that did it. Leave the embarrassing first take in the breakdown.

*The festival closes when we run out of impossible shots. We have booked the hall indefinitely.*
