![The Reykjavík Festival of Impossible Shots. A dragon and its rider fly over Hallgrímskirkja. Two coffees are getting cold.](docs/images/impossible-shots.svg)

# ConceptStudio · The Reykjavík Festival of Impossible Shots

*Midnight programme · 12 December 2026 · Admission is free. The GPU has other ideas.*

> A man walks into a kitchen. A woman stops stirring her coffee.<br>
> Apparently we need a film studio for this.

This is the roadmap. Each film starts with something a director should be able to ask for. **The screening test** is what we'd have to see or hear to take it off the programme. The order is an editorial bet on what to tackle next. Anyone on the crew can pitch a film.

[Opening night](#opening-night) · [The main competition](#the-main-competition) · [Shorts](#shorts) · [The projection booth](#the-projection-booth) · [Submit a film](#submit-a-film)

## Opening night

### 01 · For the Love of God, Stop Stirring
*The Kitchen · 14 seconds · Rough cut*

**INT. KITCHEN — MORNING**

She stirs. At one second he appears behind her. At four seconds the spoon stops. At five, cut to him.

Play it twice. In the first version the camera is close enough to hide the door. In the second, we get three seconds to wonder whether she knows he's there. Use the same sound and the same two seconds of him waiting.

We got the reveal. She kept stirring. The edit held her hand and cup still for a second and cut the clinking. The longer take grew diagonal stripes and she slid the second cup about five seconds late. The pose guide showed the actors. It had no spoon.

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

1. Train a reusable LoRA on the pruned H3 **Ref2VA** video checkpoint. The [current H3 training recipe](pod/scripts/h3_recipe.py) selects pruned FL2VA.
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

## Shorts

| Film | Where it stands | Screening test |
| --- | --- | --- |
| **The Extra in the Bathroom** | Proposed prompt check | A director attaches a location and accidentally writes a different room into the shot. Highlight the conflicting words and any unused reference in that beat. Let deliberate overrides stand. |
| **The Mannequin's Revenge** | [Media checks exist](app/Sources/ConceptStudio/RefPackMediaPrep.swift). [Image editing is planned](app/docs/IMAGE-GENERATION-PLAN.md). | From Cast & World, dress a neutral wearer, clean a plate and review the originals beside the edits. Carry the same action into shot frames, blockouts and training pictures. Warn about changed faces. Mark generated edits in the app and leave exported pixels clean. |
| **The Most Expensive Bad Haircut in Iceland** | Proposed quick test | Before committing to a long scene, quote and run a short preview with the actual cast and wardrobe. The director can catch the wrong face, coat or room and fix it once on the asset. |
| **A Second Opinion** | [LTX-2.5 render plan](app/docs/LTX-RENDER-PLAN.md) | Render a clip with sound, end frames and a character adapter trained on dev. Test likeness on distilled. Cut it beside H3 and export. A decision remains on where to choose the model. |
| **The Dragon Has Lost Its Passenger** | [Rig proposal](app/docs/shots/proposals/dragon-rig.md) | Bank a fifteen-metre dragon over Reykjavík. The rider stays on its back in the viewport and the exported guides. Check the silhouette from the street. |
| **Your Reference Isn't on the Guest List** | Proposed. [The serverless worker reads every file from the Hub](app/docs/SERVERLESS-RENDER.md). A RefPack built in the app stays on the Mac, so the take stops at “Check the Hub RefPack”. When and where the app publishes is an owner decision. | Build a RefPack of a person, press the serverless button and get a take without visiting the Hugging Face site. Before anything leaves the Mac, the sheet says which packs go up, how large they are and that the repo is private. Before anything is charged, it has checked that the read token reaches that repo and the gated checkpoint. |
| **The Hand Was Fine on the Pod** | [Repairs exist](app/Sources/ConceptStudio/Production/TakeRepair.swift). The serverless route returns one MP4 and offers no repair, enhancement or finishing. No repair or finishing run through the app on a GPU is on record yet. | Render a take serverless. Fix one hand and finish the take without renting a pod. Compare with the same repair on a pod. The original take is one move away. |
| **Postcards from Step 500** | [Deferred, not cancelled](app/docs/BETA-PLAN.md). Training shows numbers and no pictures. | During a run, watch the same prompt at every checkpoint. Stop the rental when the face arrives. Pick the checkpoint from the pictures. |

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
| **One fresh Mac** | [Tester guidance](https://github.com/RationallyPrime/concept-studio/pull/209) and [RefPack descriptions and voice binding](https://github.com/RationallyPrime/concept-studio/pull/210) are in review. Walk through a missing key, a gated model and an asset with both pictures and voice. Update the front page to show the filmmaking journey alongside training. |
| **One sleeping Mac** | Run the [beta rental checks](app/docs/BETA-PLAN.md#b4--guard-checks-in-the-gpu-acceptance-session-s) on training and production images. Quit, disconnect, close the lid, extend a rental and hit a cap. Verify provider state and reopen the finished work. |
| **Two signed builds** | [Test the updater](app/docs/APP-STATUS.md) across an actual upgrade, including a cancelled quit during a rental. Verify projects, Keychain access, the reporting choice and first-use notices after relaunch. |
| **One cold queue** | [Both H3 routes have rendered](app/docs/SERVERLESS-RENDER.md). Repeat from the installed app with a new account setup. Compare a 20-second take on a pod and serverless with identical settings. Report queue, startup, execution, download and actual charge separately. Check 96 GB first, then measure smaller viable pools. |
| **One crash with an audience** | Verify the [beta reporting path](app/docs/BETA-PLAN.md) with a test crash. Check the symbolicated report, confirm that private project content stayed home and repeat with sharing disabled. Decide the public default before release. |
| **One very large RefPack** | [Serverless builds](app/docs/SERVERLESS-PLAN.md) and [Hub-backed renders](app/docs/SERVERLESS-RENDER.md) exist. Test an explicit private Hub transfer for build inputs beyond the inline cap. Verify byte parity and show what must remain local. |
| **One clean worker** | The native fitting tests loaded RES4LYF during worker startup. Establish which sampler choices the released worker can run unmodified. Offer `res_2s` with `beta57` reproducibly or flag the missing dependency before charging. |
| **One feed that answers** | The update feed returns 404. No build with the updater has been published and the newest public download is 0.7. Publish a build with [the release script](scripts/publish-release.sh) from a Mac that holds the notary profile and the signing key. Then the front page's “signed, notarised” is true again and the two signed builds have somewhere to meet. |
| **One stranger's account** | The default training model is gated. The pod render route boots from a private kit and its on-pod prompt writer offers one model a stranger can't download. From an account that isn't ours, train and render once. Every route a tester can see either works or sits behind the advanced switch. |
| **One credits reel** | Open the installed app and find the licence for each thing it carries: the updater, the ONNX runtime, the YAML parser and the face model. Record the owner's sign-off on the [terms and privacy wording](app/docs/BETA-PLAN.md) and confirm the contact address before the first invitation goes out. |
| **One green light that means it** | Five of the last thirty CI runs failed, in shot-step navigation, scene-edit layout and one watchdog kill. Submitting, following, stopping and collecting a serverless render have no tests. The worker image is pinned by tag. Fix or remove the flaky tests, drive the render route against a fake endpoint and pin the image by digest. |
| **One honest programme note** | [The serverless build plan](app/docs/SERVERLESS-PLAN.md) still says nothing is built. Three decision records and the status page describe an earlier app. Bring them up to date in the same change that ships the thing they describe. |

[Crew business · Open proposal for the Weave review loop](https://github.com/RationallyPrime/concept-studio/pull/183)

## Submit a film

Give it a title. Write the line a director would actually say. Tell us what happens today, then name the shot that would convince a sceptic. Link the existing plan or pull request if there is one. A short gets one row. Promote it when it earns the screen time.

Once the shot works, replace the pitch with a link to the result and the build that did it. Leave the embarrassing first take in the breakdown.

*The festival closes when we run out of impossible shots. We have booked the hall indefinitely.*
