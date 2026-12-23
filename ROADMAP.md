![The Reykjavík Festival of Impossible Shots. A dragon and its rider fly over Hallgrímskirkja. Two coffees are getting cold.](docs/images/impossible-shots.svg)

# ConceptStudio · The Reykjavík Festival of Impossible Shots

*Third call · 15 December 2026 · Admission is free. The GPU has other ideas.*

> A man walks into a kitchen. A woman stops stirring her coffee.<br>
> Apparently we need a film studio for this.

This is the roadmap. Each film starts with something a director should be able to ask for. **The screening test** is what we'd have to see or hear to take it off the programme. The reel numbers are for finding a film. The running order below is the proposed production plan. Anyone on the crew can pitch a film.

[Running order](#running-order) · [Opening night](#opening-night) · [Main competition](#the-main-competition) · [LTX](#the-lightricks-retrospective) · [H3](#the-minimax-masterclass) · [Co-productions](#international-co-productions) · [Shorts](#shorts) · [Restoration](#the-restoration-department) · [Projection booth](#the-projection-booth) · [Research and tickets](#keep-the-take) · [Award winners](#award-winners) · [Submit a film](#submit-a-film)

**Crew rule** · Every substantial pull request must update this file in the same PR. [Authors and reviewers](AGENTS.md) keep the screening test honest.

**Which print have I got?** [Latest installer and release notes](https://github.com/RationallyPrime/concept-studio/releases/latest) · [Older builds](https://github.com/RationallyPrime/concept-studio/releases). “On main” means the source is there. A screening records what somebody actually tried.

**21 December · The 0.9 programme.** The [first cut](README.md#make-your-first-cut) now leads into two City Lights exercises. [Audition Nora](app/docs/manual/Manual.md#audition-a-voice-for-nora) separates choosing a voice from approving one reading. [Review the rooftop cut](app/docs/manual/Manual.md#watch-a-change-in-context) shows how to compare takes and what happens to a note when the moment it describes is trimmed away. With [casting](https://github.com/RationallyPrime/concept-studio/pull/375) and [review fixes](https://github.com/RationallyPrime/concept-studio/pull/379) together, the manual label check and 49 focused local tests passed, including a five-scene project reopening with 7,920 frames and 42 recordings. Check the manual and practice project inside the signed disk image before publication. See [GitHub Releases](https://github.com/RationallyPrime/concept-studio/releases) for distribution status.

**21 December · Reading the meter.** [The manual](app/docs/manual/Manual.md#check-your-production-costs) now follows a render estimate from Compute to Terminal, explains the LTX shot limit and covers checkpoint delivery on temporary storage. A local [City Lights](app/docs/manual/Manual.md#open-the-city-lights-practice-project) copy returned $0.18 in known estimates and no per-take average. Choosing a take, reading the new revision and trimming Arrival to frames 12–47 left a 284-frame cut. The rebuilt Help passed the label and link checks with all 18 figures. Repeat the Help and project checks inside the final signed release.

## Running order

**21 December · The kit pod runs this repository's cockpit.** The cockpit pack's [browser extension](pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/web/mmh3_cockpit.js) and its four `/mmh3` routes (run status, writer model status, saved speed presets) are back in the pack, so the owner's own kit pods can install H3Forge and ClipLoops from here and still open the cockpit graph in ComfyUI's UI. The app never loads them. [Fixtures](pod/render/tests/cliploops/test_cockpit_web.py) check that every route the extension calls is served and that a saved speed preset round-trips. Loading prompts from a run now keeps each shot's saved negative, and a prompt file's `=== encoded shot N ===` sections are skipped instead of joining the previous shot (both found in review of the restore). Not yet screened: a kit pod booting this pack and opening the v4 cockpit graph. The boot script change lands separately in the private production repository.

**16 December · Where the take lands.** New managed render rentals override the template’s volume. Studio downloads completed takes to the Mac. Stop erases any files that remain only on the pod. Studio names pending renders before a manual stop and defers its own idle stop during collection. The pod’s independent idle timer and spending limit still apply. Existing rentals keep their disk settings. A Secure Cloud RTX PRO 6000 returned no mounts despite a 10 GB template. The [watchdog](app/Sources/ConceptStudio/Resources/Cockpit/pod_watchdog.py) still enforces spending and idle stops. A missing expected mount still fails closed on retained rentals.

**16 December · Worker screening.** [H3 and LTX queue pins](app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift) use the pod tree from [#354](https://github.com/RationallyPrime/concept-studio/pull/354). The serverless Ref2VA test delivered a 768 × 448 movie with sound. On the same LTX worker, the first and repeat text takes delivered identical 512 × 960 files with sound. [Timings and limits](app/docs/SERVERLESS-RENDER.md#16-december-2026--worker-screening) apply to these synthetic requests. This is a private build change.

Three crews share one kitchen. At each screening, bring the smallest working cut the others can use. Keep an unproved live step on the bill even when the fixture passes.

| Call | Director and editor | Models and cast | Getting it home |
| --- | --- | --- | --- |
| Now | Carry [Blockout order and trims](https://github.com/RationallyPrime/concept-studio/pull/280) into Edit. Compare rehearsal and take on [one clock](#opening-night). | Check [what the shot needs](#shorts) and the [LTX prompt](#the-projection-booth) before a take. | Recover a paid result safely. Check the [new account journey](#the-projection-booth). |
| First screening | Reopen the kitchen edit. Find the exact frame where she stops. | Compare [H3 guides](#the-minimax-masterclass) with LTX Layout to Render. | Start LTX without an H3 download. Prove worker delivery, cancellation and recovery. |
| Second screening | Change her coat. Keep the hand on the cup. | Compare [direct video, structure and a composite](#international-co-productions). | Compare the full price per approved take, including failed attempts. |
| Third screening | [Reuse a take](#the-restoration-department) and direct one repair. | Test the [fitting](#02--whose-bloody-legs-are-these) on unseen people and the selected adapter on its warm pod. | Open the delivered edit in a real editor. Upgrade a signed build. |
| Private preview | Ship [Lanternfall](#10--lanternfall) with a storyboard and playable edit. | Show where each reference went and which settings survived. | Prove a clean install, then invite testers. Public distribution follows its own checks. |

**First joint screening** · On a clean Mac, a filmmaker builds a person, an outfit and a room, approves a photograph and brings it to life. One private upload per new RefPack. Watch the film, reopen the project, then check the bill.

## Opening night

### 01 · For the Love of God, Stop Stirring
*The Kitchen · 14-second comparison + 5-second encore · Rough cut*

**INT. KITCHEN — MORNING**

She stirs. At one second he appears behind her. At four seconds the spoon stops. At five, cut to him.

Play it twice. In the first version the camera is close enough to hide the door. In the second, we get three seconds to wonder whether she knows he's there. Use the same sound and the same two seconds of him waiting.

We got the reveal. She kept stirring. The edit held her hand and cup still for a second and cut the clinking. The longer take grew diagonal stripes and she slid the second cup about five seconds late. The pose guide showed the actors. It had no spoon. A new ending anchored to the last wide frame finally kept the same table and chair as she slid the cup. We still owe the original performance its four-second stop.

- **On main** · [Shared blocking, seated poses, cup actions and photographed camera crops](https://github.com/RationallyPrime/concept-studio/pull/208).
- **[On main](https://github.com/RationallyPrime/concept-studio/pull/286)** · Take review can put the rehearsal beside a take on one clock, with the take’s sound. It opens the exact pose guide the take was sent. Takes sent no guide get a rehearsal rebuilt from the blocking, labelled as rebuilt. Blockout’s marks are on the timeline, and picking one counts how many frames early or late the take is. Proved on fixtures with a cue seven frames late in a 362-frame shot. Still to do: open the real kitchen take and its rehearsal.
- **Which marks reached the model** · Pick a cue in Take review and a line says [what was sent for it](app/Sources/ConceptStudio/Production/TakeCueReach.swift). New takes record whether the pose guide or layout boxes drew that person at that frame. Spoken lines are checked against the prompt sent. A “Guide” mark sends no picture, and the line says so. Proved on fixtures for both guide kinds. Older takes say what was not recorded. Still to do: read it on a new kitchen take.
- **Next** · Test a guide that actually carries hand–prop contact. Investigate the grid separately using the original 362-frame shot.
- **Screening test** · Scrub both cameras at 1 s and 4 s. Play the raw takes beside the rehearsal. Measure the entrance, spoon and sound against the marks. Show any repair. For the encore, she slides the other cup towards the empty chair without looking round.

**Same moment, other take.** A trim in Edit now keeps its place in time when another take is chosen. [The choice](app/Sources/ConceptStudio/Production/TakeReviewChoice.swift) used to carry the frame numbers over, so a cut at two seconds in a 24 fps take moved to one second in a 48 fps take. Each use of the shot keeps its own trim, and the confirmation shows the frames before and after. [A fixture](app/Tests/ConceptStudioTests/TakeReviewChoiceTests.swift) covers two uses with different trims, an untrimmed third and a reopen. Edit’s order and trims already survived later changes in Blockout. Still to do: play the kitchen edit with a real 48 fps take.

**Then put it in the installer.** Give a first-time filmmaker a cleared copy with the rehearsal and saved takes. From a clean Mac, move the camera until we discover him exactly when she does. No account or rental needed to try that.

## The main competition

### 02 · Whose Bloody Legs Are These?
*Wardrobe · Ref2VA training on main · Transfer quality still on trial*

> “I wanted his jacket. I was quite happy with my own legs.”

A customer gives us a portrait and a full-length photograph. The shop gives us a suit on a different man. Keep the customer's face, shoulders, chest and limb proportions. Borrow the cut, cloth, buttons and shoes.

**The trick is in the catalogue shoot.** Photograph three differently built people in neutral clothes and then each in the same looks. For one example, supply A in neutral clothes and B in the windowpane suit. The answer is a real photograph or clip of A in that suit. Swap roles. With three wearers, each can borrow from the other two. That's six pairings per look and setup. Keep additional people and suits out of training for the exam.

**The projector works. Does the suit fit?** [Ordered training inputs](https://github.com/RationallyPrime/concept-studio/pull/217), [paired datasets](https://github.com/RationallyPrime/concept-studio/pull/221) and [Train an outfit change](https://github.com/RationallyPrime/concept-studio/pull/233) now reach pruned Ref2VA. Keep the person and wardrobe separate from the target. Match the [picture numbering and descriptions](app/Sources/ShotsMedia/ShotPromptReferences.swift) at training and inference.

A [four-step synthetic run](app/docs/APP-STATUS.md#training-and-filmmaking-on-main) recovered the selected checkpoint. The pictures showed no convincing improvement in transfer. Next, run the [blind exam](https://github.com/RationallyPrime/concept-studio/pull/225) on real, consented pairs. Hold seeds and action fixed. Change the catalogue wearer alone, then the customer alone.

**Screening test** · On unseen people and suits, a blind viewer can pick the right customer and the right suit from alternatives, even after a turn. Compare body proportions with the real dressed target and inspect the checks at the lapel frame by frame. Report losses as well as wins. Physical fit and size advice need their own measurements.

**Two possible sequels** · Test a performance LoRA for fastening a jacket, turning and checking a cuff. Test a textile LoRA separately against fine corduroy and windowpane checks in motion. Keep a plain fitting beside the fashion film so we can catch a flattering lie.

**F58 · Pass the prop.** Under Training → Pair photographs → Prop action, choose a character, an item and a separate result. Write their action using the two numbered subjects. Two offline examples survived reopening and reached the training fixture with the right bytes, captions, order and pruned Ref2VA recipe. X09 still needs a consented pilot and blind checks on unseen people and props.

**Beyond the fitting room** · Try the same lesson with an actor, a costume and a room. Can the actor enter a new location without acquiring its previous occupant's hair?

### 03 · I Liked Take Four
*Director’s Note and the half-second edit [on main](https://github.com/RationallyPrime/concept-studio/pull/227) · Compound revisions proposed*

> “Keep the performance and the light. Fix her left hand, put her back in yesterday's coat and give him half a second to think before he answers.”

The app already has [region, span and dialogue repairs](app/Sources/ConceptStudio/Production/TakeRepair.swift). Give the language model the chosen take, the previous shot and the edit. Let it point to the hand, find the coat, and check for twelve spare frames before suggesting another render. Show the proposed changes, what stays untouched and the cost before committing.

**Which take is in the cut?** In [Take review](app/Sources/ConceptStudio/Production/TakeReview.swift), the checkmark and **Chosen** sit beside the caption. The orange border follows the pane you’re inspecting. A native side-by-side preview showed take 1 chosen and take 3 selected, with both pictures unobstructed.

**Why I didn’t like take three.** A finished take can be [approved or rejected with a reason](app/Sources/ConceptStudio/Production/TakeVerdict.swift). A rejection always needs one. Changing your mind adds a verdict and keeps the earlier ones. New takes also record the exact version of every appearance they used, so the app can say when Nora has changed or has a newer RefPack since. The take itself never changes. Older takes recorded nothing, and the app doesn’t guess. The `production inspect` command prints the verdict, the reason and what has changed, for agents planning the next attempt. [Tests](app/Tests/ConceptStudioTests/TakeVerdictTests.swift) cover both. Still to do: use past verdicts when writing the next prompt.

**F20 · Follow that coat.** KRA-1562. **Track a mask…** in Take review follows one drawn garment or area through the marked frames, on the Mac. Hands or a crossing actor can be protected, any frame can be redrawn, and [one prepared picture per frame](app/Sources/ConceptStudio/Production/RepairMaskStore.swift) can be used instead. Where the tracker loses the part, the frame is marked lost and has no mask. An approval covers a chosen range, stays with that exact movie and clears on any change. Approved masks can be saved as PNGs. [Tests](app/Tests/ConceptStudioTests/RepairMaskTests.swift) follow a garment until a figure crosses in front, then correct it. F39 uses an approved mask for managed H3 repairs. Union replacement and LTX repair still need their own screenings. Still to do: real hands, coats and crossings from X05, X06 and H11, where drift needs judging by eye.

**Longer LTX shots.** Setup and the [worker](pod/scripts/ltx_serverless.py) now accept LTX renders up to 993 frames, the last valid step within the [pinned audio node’s range](https://github.com/Comfy-Org/ComfyUI/blob/4fcb66254e833ef1f22a81f8bcdd033b57579618/comfy_extras/nodes_lt_audio.py#L93-L107). A 20-second take uses 481 frames and a 30-second take uses 721, including the endpoint. Local tests cover the duration checks, model switching and worker validation through 993 frames. Training previews keep their own limit. Screen long takes for memory use, sound and visual continuity before shipping the updated app and worker together.

**F08 · Everyone on one sheet.** KRA-1550. In Advanced, an LTX shot offers **Render with Ingredients…** on Setup. It shows the approved Cast & World sheet with its panels in order, the director’s description and action, the model files, and the pod’s hourly price and spending ceiling. [The check](app/Sources/ConceptStudio/Production/LTXIngredients.swift) reads the rented pod’s own list of nodes and files, names anything missing, and runs again before upload. It replaces the block that refused every Ingredients take. The director picks BF16, which L04 specifies, or the INT8 files ordinary LTX clips use. The take records the choice, and one never stands in for the other. A description written for an earlier sheet has to be checked first. Sheets now take the size LTX will render, so a 960 × 544 shot no longer gets a sheet that is always refused. [Tests](app/Tests/ConceptStudioTests/LTXIngredientsRenderTests.swift) press the real buttons against a scripted pod, deliver a 121-frame movie and reopen it. Ordinary LTX is unchanged. Still owed: a worker with the LTX node pack and the 2.5 adapter, then the L04 and L05 screenings, including BF16 against INT8. Lightricks’ own 2.5 workflow uses adapter strength 1.3 and the `euler_ancestral_cfg_pp` sampler. Ours uses 1.0 and `euler_ancestral`, so L04 should compare them.

**F26 · Sketch it small, then frame it.** KRA-1569. In Advanced, an LTX shot has a **Draft** switch on Setup. A draft renders once, without the second pass, on the same files as ordinary LTX. Choose one in Takes and **Pixel 2×…** shows the new size, what may change, the model files, and the pod’s hourly price and spending ceiling. It then queues one larger take. The draft stays chosen, keeps its frames and sound, and is sent byte for byte. [The check](app/Sources/ConceptStudio/Production/LTXPixelUpscale.swift) names any node or file the rented pod lacks and runs again before upload. It replaces the block that refused every draft and enlargement. Draft works on the LTX queue with text or a first frame. Last frames need the full recipe. Pixel 2× still needs a managed pod. [Tests](app/Tests/ConceptStudioTests/LTXPixelRenderTests.swift) render a draft, choose it, enlarge it from 512 × 960 to 1024 × 1920 through the real buttons against a scripted pod, and reopen both. Still owed: a worker with the LTX node pack and the 0.33 GB Pixel adapter, then L17 on real drafts. Lightricks publishes a Pixel workflow for 2.3, not for this 2.5 adapter. It starts from the encoded video and feeds the sound into sampling. Ours starts from noise and puts the draft’s sound back afterwards, so L17 should compare them.

**F19 · Same performance, new set.** KRA-1561. **New set…** in Take review puts a performance over a still or a 24 fps movie, [on the Mac](app/Sources/ShotsMedia/PerformanceComposite.swift), with no model run. It uses a mask approved in F20 for every frame, shows which side of the mask is kept, and previews any frame at actual size. The result is a new ProRes take beside its source. Only the set that was previewed can be used, and HDR or wide-colour movies are refused. The take records the source movie, mask and set by digest. The edit doesn't change until the take is chosen. [Synthetic tests](app/Tests/ConceptStudioTests/TakeRecompositionTests.swift) check half coverage against its linear-light value, exact copies of kept pixels before encoding, identical decoded sound, a moving set frame by frame, reopening, stopping and refusals. Still to do: try it on a real performance, where hair, feet, coloured edges and unmatched light will decide whether it's useful. F17's generated matte is separate and not built.

**F45 · Read the fine print.** KRA-1588. Each proposal now shows its source take, frames, repair box, price basis and [what happens to picture, performance, sound and length](app/Sources/ConceptStudio/Production/RevisionScope.swift). Those lines describe the edit itself, never the model's opinion. If the director asked to keep something an edit changes or cannot promise, the sheet says so. Requests outside hand, coat and pause are listed as not possible. The same lines appear in the repair sheet for spans and dialogue. A changed take or trim stops the repair. [Fixtures](app/Tests/ConceptStudioTests/DirectorNoteTests.swift) compare the promises with the frozen request. Still to do: the twelve paired X07 requests with a live model, and a delivered repair measured against its promises.

**F61 · One note at a time.** KRA-1603. When a note asks for a repair and a pause, the pause now waits with the repair. Once the repair is delivered, the note shows it beside the current take and [**Use this repair**](app/Sources/ConceptStudio/Production/DirectorRepairChoice.swift) puts it in the cut with the same trims. The pause is then worked out again on the repaired take. Each step can be undone, newest first. An unfinished, damaged or outdated repair is refused, and so is one checked while the edit changed. [Fixtures](app/Tests/ConceptStudioTests/DirectorRepairChoiceTests.swift) cover the chain. Still to do: the same chain with a live model and a delivered repair (X07).

**The frame you marked.** Some movies store frame times rounded to a millisecond. On one of those the director’s note sent the model the frame before the marked one, for 13 of 20 frames tested. The note, its previews and the repair comparison [now read each frame at the movie’s own time](app/Sources/ConceptStudio/Production/TakeReviewClock.swift). Proved on a fixture whose frames can be told apart.

**Screening test** · Approve the pause alone. Hear the extra beat. Compare the two cuts in sync, confirm the picture outside the change survives and return to the original take in one move.

**Undo in Edit.** Trims, removals, repeats, moves, added shots, take choices, repairs used from a note, finishing and loudness [can be undone and redone](app/Sources/ConceptStudio/Production/SceneEditHistory.swift) with ⌘Z or the button above the cut. A step applies only if the saved edit is the one it left behind, so it never overwrites a change it did not record. The history lasts while the production is open. Still to do: a pass by hand on the kitchen edit.

**What did she say?** Export can save the spoken lines [as subtitles](app/Sources/ShotsMedia/SceneSubtitles.swift), an .srt file beside the movie, beside each clip, or in the edit list’s folder. `production export --subtitles` does the same from Terminal. The words are [the ones the chosen take was made from](app/Sources/ConceptStudio/Production/SceneSpokenLines.swift), with a repaired line in place of the one it replaced. They follow trims, repeats and splits, and a line that is mostly cut away is left out. [Tests](app/Tests/ShotsMediaTests/SceneSubtitlesTests.swift) cover each of those, finished takes, two people at once, long speeches and names already in use. Times come from the marks in Blockout, not from listening, and a line without a recording gets an estimated length. Still to do: watch a scene of real takes with them on, and open the file in Final Cut or Resolve.

### 04 · There Is Only One Ball
*One uninterrupted minute · Continuity test*

A man carries a ball in. A woman takes it and walks out. The camera follows her. For an added insult, do the handoff in the overlap between two generation windows.

H3 shots already run past fifteen seconds in overlapping windows. [Per-window cast selection](https://github.com/RationallyPrime/concept-studio/pull/192) is in. A previous comparison briefly produced a spare ball. Another version let her arrive with it. That alone doesn't tell us whether the model or the windowing caused it.

**Screening test** · Move the handoff into and out of an overlap. Keep the cast numbers stable. Both windows need everyone visible across the join. Watch hands, costume, lip sync and room tone through each boundary. Before spending, let the director inspect the exact tags, compiled text and reference token count for each window. [The automatic RefPack budget was deliberately removed](https://github.com/RationallyPrime/concept-studio/pull/206).

### 05 · The Photograph Before the Film
*Native H3 Image on rental · First-frame handoff screened*

> “Put her in the green dress, standing beside the window. Let me see it before she moves.”

Pick a person, outfit and location in Cast & World. Use the same still-image RefPacks to make four photographs, edit the favourite, then choose that frame to open a video. Keep the original, the edit and the references together. [H3 Image](https://github.com/RationallyPrime/concept-studio/pull/216) uses the rental. [Sunburst, Flare and Nano Banana 3](https://github.com/RationallyPrime/concept-studio/pull/253) use the Mac’s configured providers.

**One asset, one publication** · Publish once to a private Hub dataset and use the same pinned source files for stills and video. Reuse their cached vision pixels and latents. The dedicated image model takes still entries and an image prompt with `subject_definitions` and `description`. Tell the director which motion or audio references belong to the video. Let them choose the stills to use. An approved frame can also start a video on its own.

**Screening test** · [Both video jobs received the chosen photograph](app/docs/APP-STATUS.md#training-and-filmmaking-on-main). FL2VA kept that composition closer in one comparison with different prompts. Repeat with matched direction. Check identity, proportions, fabric and room layout. Verify identical source digests, zero repeat builds or uploads for unchanged packs, and a separate time and cost for each operation.

### 06 · The Hand Was Fine on the Pod
*Serverless post-production · Main competition*

> “Fix those fingers. Leave the eyebrow alone. That took us eleven takes.”

[Repair and finishing](https://github.com/RationallyPrime/concept-studio/pull/228) and [refinement on another worker](https://github.com/RationallyPrime/concept-studio/pull/244) are on main. The [live worker screening](app/docs/SERVERLESS-RENDER.md#repair-and-finish-screening) used a test driver and Swift collection. Repeat from the installed app with a real performance and compare against the pod result.

Mark the hand and time span, replace a line of dialogue, refine the latent, upscale to 4K and interpolate to 48 or 60 fps. Quote each choice. The directing assistant should be able to request the very same operations. Bring the result home without asking the director to manage a rental.

[Standalone H3 graphs](pod/render/graphs/README.md) open the repair (masked interval renoise with a pinned keyframe) and Viggle Remake swap, edit and long-take continuation as separate ComfyUI graphs, ready to be folded into the cockpit later. They pass ComfyUI's own prompt validation on a CPU with stand-in model files and a [test](pod/render/tests/test_standalone_graphs.py) keeps the two file kinds in step. Not rendered, so no picture from them has been judged yet; enhance and the RefPack functions are still cockpit-only.

**Screening test** · Run the same repair on a pod and a serverless worker. Compare the repaired hand and the untouched performance. For dialogue, check the picture and sound outside the line. Verify sync, cut boundaries, dimensions and frame rate on export. The original take is one move away. This gives *I Liked Take Four* something concrete to direct.

### 07 · We Have Got to Stop Meeting Like This
*The projectionist's competition entry · Serverless performance*

> “I have already downloaded this sixty-gigabyte model three times today.”

The [20-second comparison](app/docs/SERVERLESS-RENDER.md#twenty-seconds-on-the-queue-and-a-pod) covered a warm queue and a pod. Show the expected wait and cost before submission. Time a new user's first render, an immediate repeat and a third after the worker count reaches zero. Use the same frozen take throughout. Check whether the weights were actually cached each time.

**Read the weights once.** The [H3 and LTX workers](app/docs/SERVERLESS-RENDER.md) link release-pinned weights without opening them for a checksum on each paid job. H3 requires the inventory pin. LTX covers the full render, Draft, Ingredients and Pixel 2×. Offline tests exercise cold and repeat staging. The previous LTX repeat spent 25.29 seconds in all staging combined. Screen the new images with the same take and report staging and total execution separately before claiming a saving.

**What took so long?** Before submitting, compare the last completed take of this shot on the same endpoint. Take settings now show the delay and execution time RunPod reports alongside the time from submission to delivery on the Mac. Reopening a fixture after a lost connection kept 93.45 seconds of delay separate from 18 seconds of execution. Only execution enters the cost estimate. A missing delay stays unknown. [Worker timings](app/Sources/ConceptStudio/Production/ServerlessMovie.swift) now survive collection and reconnect. Both H3 and LTX report input and weight preparation, rendering including ComfyUI startup, and time spent streaming results. The last figure measures the worker’s end of the transfer. [Offline checks](app/Tests/ConceptStudioTests/WorkerTimingTests.swift) cover missing and invalid timings without inferring a charge. Still to do — compare a cold start, a warm repeat and a new worker after scale-down with actual billing. Isolate weight loading from generation where the worker can measure it.

**Screening test** · Separate queue delay, worker startup, model loading, reference transfer, generation and download where measurable. Record the billed amount beside the estimate. Test one change at a time. Pick the fastest reliable configuration that preserves the result. A warm worker's best time makes a terrible promise to a first-time customer.

**F47 · What did the chosen take cost?** In Compute, open Production costs for the current project. It groups estimates by shot, including failed attempts, repairs and finishing, and counts a recovered job once. A fixture follows five attempts through selection and reopening. Missing costs stay unknown. The average appears only for complete estimates with a chosen take. X08 still needs a provider statement to reconcile actual charges, including startup, idle and storage.

**While the meter is running.** [Compute](app/Sources/ConceptStudio/Compute/ComputeView.swift) separates the estimated rental cost from this month’s finished jobs and identifies missing cost records. A rental with a missing key prompts you to reconnect. A native preview showed one running job and one finished job. The billing and playback tests ran locally. Check the layout on a small display in the next signed build.

### 08 · The Director Has Entered the Chat
*Four rehearsals · [Reveal timing on main](https://github.com/RationallyPrime/concept-studio/pull/231) · Broader direction proposed*

> “You know that scene in the kitchen? Give me four alternatives where we discover him at different moments. Keep everything else as close as possible.”

The assistant reads the project's cast, locations, approved takes, rehearsal, cameras, timeline and available tools. It uses the same editing operations a director can use by hand. Show the four setups, the reveal frame in each, what can be reused, what changes and the estimated spend.

**Screening test** · Rehearse all four for free. Approve two. Get exactly two new takes and keep the original scene intact. A question about the scene must never start a render.

**Show me where it breaks · Editorial review player.** “Watch the cut overnight. In the morning, take me straight to each problem and show me what else we shot.”

Today the director can mark a frame in Edit, give a Director’s note and compare takes. In a separate local review of *The Daggers*, a player paired timecoded notes with the cut, alternate performances and a voiceover audition. A tighter crop covered a jump between takes while keeping the original delivery. That comparison is the reference for the in-app experience.

On request, have the assistant review a saved cut and prepare a session the director can reopen. Each note plays the moment with a little context on both sides. Loop it, slow it down, then switch between the original and an alternative from the production’s own takes. Audition a trim, crop or sound change in place. Where a repair needs rendering, mark the frames, show the cost and wait for approval. Let the director accept, revise or dismiss each suggestion separately. Keep the source takes intact.

[Editorial review](app/Sources/ConceptStudio/Production/EditorialReviewView.swift) opens from **Review cut…** in Edit (with ½-speed and loop transport controls added to both the review player and [Take review](app/Sources/ConceptStudio/Production/TakeReviewTransport.swift)). A reopenable review session lives beside the scene in `review.json`, separate from `scene.json`, so review and auditions never alter the saved cut or original takes and never start a render. Each timecoded note plays its moment with surrounding context, loops, slows to ½ speed, and switches instantaneously to unused takes from the production or to reversible crop, trim and synced audio auditions. Accepting a local trim, take swap, or sub-span crop ([SceneCrop](app/Sources/ShotsMedia/SceneCrop.swift)) writes only the approved change through the app’s existing edit operations and undo history, keeping sound, duration and source takes intact. A crop on only part of a placement is refused where splitting there would change the scene’s length, as Split in Edit already does for takes that are not 24 fps. An accepted crop also travels in the Final Cut or Resolve edit list, as that clip’s scale and position over the whole uncropped media. Proposed repairs that require rendering stay labelled separately, show marked source frames, [RevisionScope](app/Sources/ConceptStudio/Production/RevisionScope.swift) and price basis, and route through [TakeRepairSheet](app/Sources/ConceptStudio/Production/TakeRepairSheet.swift) or [DirectorNoteSheet](app/Sources/ConceptStudio/Production/DirectorNoteSheet.swift) on explicit approval. On-request assistant cut review ([EditorialReviewAssistant](app/Sources/ConceptStudio/Production/EditorialReviewAssistant.swift)) uses the existing shot prompt model endpoint and refuses to invent take IDs or queue renders. Stale-cut detection compares the saved cut’s sorted-key SHA-256 revision against the review baseline, names what changed, and blocks blind application of outdated notes until acknowledged.

Offline [fixtures](app/Tests/ConceptStudioTests/EditorialReviewTests.swift) verify the shared repeated-take cut (two placements of one take plus an unused alternate) against the native CLI contract before and after one approved trim and reopening, verify the close-up/take-swap-dismiss/closing-voiceover screening sequence, verify stale-cut drift reporting and refusal, and verify on-request assistant review with a scripted model client. They also cover a sound audition that enters partway through a note, an alternate take delivered at another frame rate, notes that slide when an earlier placement is shortened, a 48 fps take, refreshing the cut during an audition, and a note that stays stale when its placement was edited elsewhere. Still to do: live screening with a real shot prompt model and a signed build on real footage, and opening a cropped edit list in Final Cut and Resolve to confirm the framing arrives as exported.

A follow-up to the merge closes five rough edges, with [tests](app/Tests/ConceptStudioTests/EditorialReviewFollowupTests.swift) that fail without each fix. Closing review while a crop or trim comparison is still loading now drops it, so nothing plays behind the closed sheet. The assistant’s opening picture of a trimmed placement with a collected finish is read at the start of the finished movie, not at the original take’s timestamp ([test](app/Tests/ConceptStudioTests/SceneFinishingTests.swift), on a re-encoded copy of the finished fixture that macOS can decode). An alternate take that is not 24 fps reads out time on its own clock. After an edit made elsewhere, a note plays and is labelled where the cut now shows its frames, before the director acknowledges anything. Acknowledging keeps a note on the moment it marked instead of widening it to the whole placement, and moves a sound audition’s cue with it; a note whose frames left the cut stays stale instead of moving onto frames it never named. These are fixtures and a local build, not a screening. Still open, for the owner: a stale note left by a split or a removed placement can only be dismissed or revised, never verified again; a note acknowledged after its take changed still widens to the whole placement; a crop on part of a placement stays refused where the split would change the scene’s length, which lifting would mean saving each placement’s timeline length in `scene.json`; and the cropped edit list has still not been opened in Final Cut or Resolve.

**Screening test** · Open yesterday’s cut and jump to a visible seam. Compare two framings over identical dialogue. Accept the close-up, dismiss a proposed take swap and try the closing voiceover without committing it. Reopen the edit and verify only the approved frames changed, the sound and duration match, and no render ran. If the cut has moved since review, show what changed before applying an old note.

### 09 · Who Called Action?
*Native ConceptStudio CLI · Saved cuts*

> “I picked take four on the Mac. Have the agent export my cut while I make coffee.”

[Inspect a production and export its saved movie](app/docs/RUNNING.md#inspect-and-export-a-saved-cut-in-terminal) from the same executable as the app. A local development build exported a four-placement cut from a copy of the kitchen project, including two uses of the same doorway take. All 336 frames matched their source trims after re-encoding (minimum frame SSIM 0.985). Inspection returned the same edit before and after export. The test used the source movies and their own audio, without a repair or a new render. Repeat on the signed build with a freshly chosen take.

**The same sound every time.** H3 makes its sound at 32 kHz and films are exported at 48 kHz. Apple’s reader sometimes lost 0.3 to 0.7 ms while converting, which left a short gap and played the rest late. Export now reads each movie at its own rate and [converts the sound itself](app/Sources/ShotsMedia/SceneSound.swift) before mixing. [Tests](app/Tests/ShotsMediaTests/SceneSoundTests.swift) compare every exported sample with a calculated tone at 24, 32, 44.1 and 48 kHz, away from the abrupt ends. They also cover 32 kHz AAC, as H3 delivers it, and 12 exports at once. Still to do: listen to an exported scene made from real H3 takes.

[Inspection](app/Sources/ConceptStudio/Production/ProductionCommand.swift) now shows each shot’s saved takes and execution estimates, including unused takes. The kitchen copy gave four matching receipts with one entry for the twice-used doorway take. A damaged copy reported an unreadable receipt and a failed attempt with unknown cost. These estimates exclude serverless startup and idle time. Still to check on a live job are the provider bill and the dedicated-pod retake limit.

**Pick take four from Terminal.** [`production choose`](app/Sources/ConceptStudio/Production/ProductionCommand.swift) selects a delivered take for a shot, and `production trim` sets the source frames of one placement by its ID. Both call the operations behind Take review and Edit, so the checks are the same: a take must be a delivered movie of that shot, a trim must lie inside the take, and a choice that would move existing trims waits for `--accept-moved-trims`, as the app asks first. [Inspection](app/Sources/ConceptStudio/Production/ProductionInspection.swift) now gives each placement its take, its source frames and its 24 fps timeline frames, and each scene a revision. `choose`, `trim` and `export` take `--revision` and stop when the cut has changed since it was inspected. [Tests](app/Tests/ConceptStudioTests/ProductionCutCommandTests.swift) use a synthetic numbered take placed twice, with a second delivered take left unused. They read the frame numbers out of each exported movie: 2 3 4 5 1 2 as built, 2 3 4 5 0 1 2 after trimming the second placement, and 10 11 9 10 after choosing the shorter take. A stale revision, a frame outside the take and an unknown placement or take change nothing on disk. A local development build repeated inspect, trim and export on a copy of that fixture. These are fixtures and a development build. Still to do: the screening test on the signed build with a real take, and the same fixture compared with the review player in film 08. Starting a retake from Terminal comes after that.

**The same charge in both places.** [`production spend`](app/Sources/ConceptStudio/Production/ProductionInspection.swift) prints Studio's Render costs report from the receipts in the project, using the same [calculation](app/Sources/ConceptStudio/Compute/ProductionSpend.swift). Inspection also shows the hourly rate, job cap and spending ceiling that were approved for an attempt on a dedicated rental. In the [tests](app/Tests/ConceptStudioTests/ProductionSpendCommandTests.swift) a serverless take placed twice, and then recorded a second time under the same job, is one line and one amount. A failed retry with no measured cost is listed as unknown and removes the per-take figure. Endpoint and job identifiers do not appear. These are synthetic receipts. The command does not read Studio's Compute queue, so an attempt with no receipt yet is missing from it. Still to do: compare both reports after one real serverless take. Starting a retake from Terminal is not built. It needs a decision on how a command approves spending, and the rental state now held by the open app must become readable without it.

Give filmmakers and agents a native Swift command line for the production the director opens on the Mac. The app and CLI share one implementation of project edits, validation, execution and billing. Both enforce the director’s limits on dedicated rentals and track serverless costs.

The [Python captioner retired](https://github.com/RationallyPrime/concept-studio/pull/266). Native Swift `ConceptStudio caption` (`validate`, `show-prompt`, `run`, `hf pull`, `hf push-job`, `hf fetch-job`, and `hf write-back`) now restores captioning, prompt inspection, dataset pull, job transfer, and private-only Hub caption write-back through `ConceptCore` in [CaptionCommand.swift](app/Sources/ConceptStudio/Caption/CaptionCommand.swift), [CaptionCommandParser.swift](app/Sources/ConceptStudio/Caption/CaptionCommandParser.swift), and [CaptionHubWriteBack.swift](app/Sources/ConceptStudio/Caption/CaptionHubWriteBack.swift), preserving repo-relative sidecar paths, rejecting nested `metadata.jsonl`, colliding stems, symlinked parent escapes, and non-empty `--to-repo` overwrites, protecting existing media/human-final sidecars, and skipping no-op commits. Offline fake-HTTP and scripted-model tests in [CaptionCommandTests.swift](app/Tests/ConceptStudioTests/CaptionCommandTests.swift) cover all of those paths; live provider and private Hub runs on a signed build remain owed. Keep `podctl` and `shots-export` available.

**Screening test** · Choose take four in the app. Close it, inspect the shot from the terminal and export the cut. Reopen the project and compare the export with the director’s edit, frame for frame. Ask both interfaces for a retake that exceeds the dedicated rental limit. Both refuse it. Run a serverless take and check that both show the same single charge.

### 10 · Lanternfall
*Flagship short · Pre-production*

> “I liked the film. Can I have a go at directing it?”

**The same Amara, a wetter coat.** Cast & World now keeps [Characters, Locations and Artifacts](app/Sources/ConceptStudio/Production/WorldEntry.swift), each with as many named appearances as the story needs. **New appearance…** starts from a copy of the pictures and description, so changing only the light or the coat is quick. Each appearance has its own RefPack and its own permanent link, so a shot stays with the one it was given. The voice belongs to the character, whatever they are wearing. Styles, movement clips and sounds belong to the film. Projects saved in the earlier format open as they are, and are rewritten only when something is next saved. An older app cannot open a project after that. [Tests](app/Tests/ConceptStudioTests/WorldEntryTests.swift) open an earlier project, copy, rename and reopen. This is the first part of the World model. Still to do: join the two Lanternfall projects on copies.

**Scene 4 is now scene 2.** The film keeps [its own scene order](app/Sources/ConceptStudio/Production/ProductionProject.swift). Production numbers the scenes and a menu on each one moves it. Earlier films open in name order until a scene is moved or added. A scene that can't be read keeps its place for when it is repaired. [Tests](app/Tests/ConceptStudioTests/StoryboardOrderTests.swift) move, damage, repair and reopen. Still to do: play or export the whole film in this order.

**One Nora, two films.** Every film belongs to exactly one [World](app/Sources/ConceptStudio/Production/ProductionWorld.swift), made quietly with the film unless it uses another one. Films made earlier get theirs when they open. Other films can use the World's characters, locations and artifacts. Each film keeps its own copy and records exactly which version it has, so it still opens, renders and travels as one folder. **Save to World** makes a new version. Other films keep theirs until they update. If a film and the World both changed the same person, the film keeps its own and says so, and nothing is overwritten. A film with its own Nora keeps her, and her shots, when the World brings another one. Voice auditions, scripts and notes never leave the film. [Every version](app/Sources/ConceptStudio/Production/WorldLibrary.swift) stays on the Mac, unchanged, without an account, and a film can go back to any of them or take the World's own copy of something it changed. [Tests](app/Tests/ConceptStudioTests/ProductionWorldTests.swift) start, share, change, collide, move and update between films. Still to do: publish and download Worlds through Hugging Face.

**The whole scene gets wet.** A scene keeps [its own cast](app/Sources/ConceptStudio/Production/SceneCast.swift): an appearance for each person, place and artifact, and who wears which outfit. An outfit belongs to nobody until it is in a scene with whoever wears it, so slippers can sit on the landing in one scene and be on somebody's feet in the next. New shots start with the scene's cast. Changing it brings along the shots that use it, in one edit that one undo puts back. A shot with its own cast changes only where it had the same person, place or outfit. A shot whose blocking or `<Picture 2>` depends on its cast stays as it was and is named. Any shot can switch to another appearance by itself. [Tests](app/Tests/ConceptStudioTests/SceneCastTests.swift) dress, change, follow, undo and reopen.

**Boards in the cut.** In Edit, a shot without a take now shows [its storyboard](app/Sources/ConceptStudio/Production/SceneBoards.swift) in the strip and the viewer: the chosen opening picture, or the blocking at the first frame the cut uses. [The blocking moves with the playhead](app/Sources/ConceptStudio/Production/SceneBoardPlayback.swift), and a chosen opening picture stays still. Exporting a movie or clips still requires a take for every shot. Fixture tests and offscreen pictures of the screen while it plays. **Open shot** goes from a board to its staging at the frame on screen, or from a take to the shot’s takes. Still to do: play a mixed cut by hand.

**Two projects, one World.** The [Lanternfall import rehearsal](docs/lanternfall-world-check.md) maps both private copies to a shared World and separate films. The inventory accounts for 280 production files and verifies the earlier 7,920-frame edit. It found one saved route with no compiled pack and 18 reference pictures that also appear in the build inputs. Next, rehearse the import on copies, check the missing pack, review what the World would publish and compare the old edit in Studio. The originals remain separate.

**Boards on paper.** **Save storyboard…** in Edit makes [a PDF of the cut](app/Sources/ConceptStudio/Production/StoryboardDocument.swift) to print or send, with no take, account or rental needed. Each placement gets [its first picture](app/Sources/ConceptStudio/Production/SceneStoryboard.swift) as trimmed and cropped, or the opening picture or blocking Edit shows without a take, with its time, length, direction, spoken lines, sound and music. Rows grow with the text, and words longer than a page go on in the next board. [Tests](app/Tests/ConceptStudioTests/StoryboardDocumentTests.swift) read the frame numbers in the pictures and the words back out of the PDF, for wide and tall scenes on A4 and Letter. The City Lights rooftop was drawn and looked at. Still to do: print one from a real scene.

**Split a shot.** The review half of F14, KRA-1556. **Split** (⌘B) in Edit [divides the shot at the playhead](app/Sources/ConceptStudio/Production/SceneSplit.swift) into two parts of the same take. While the parts still meet, the cut between them can move without changing the scene's length. Each part is trimmed, moved and finished on its own, so motion smoothing never runs across the cut. [Tests](app/Tests/ConceptStudioTests/SceneSplitTests.swift) export the cut before and after and find the same frames and sound. Still to do: try it by hand on a take with a real camera cut. Asking LTX for planned cuts waits for L08, and the app doesn't find cuts by itself. Takes at other frame rates can be split and re-cut only where [both parts still add up to the same length](app/Sources/ShotsMedia/SceneCutDivision.swift), so later shots never move. The measured time of every frame decides that, so uneven movies work too. Tests cover seven frame rates from 12 to 60 fps, uneven frames, and a 48 fps movie used twice, through reopening and undo.

Ship the finished short beside an editable production. Start with a script, storyboard, named cast, wardrobes, items, places, performances, sound and cleared examples of each supported reference type. Carry the chosen look from the art tests into the boards. Follow a panel into blocking, camera, prompt, raw takes, repairs and the cut. Keep the kitchen as the smaller directing exercise.

**It travels.** A production can be handed over as one folder. [A test](app/Tests/ConceptStudioTests/PortableProductionTests.swift) moves one with cast pictures, a location photo, an approved reference sheet, two takes and a trimmed edit, with nothing left at the old place. It reopens, switches takes, recuts and exports, and no file inside holds the old path. Adapters trained on another Mac are not in the folder. Still to do: the film itself, and the same test by hand on a clean Mac.

**World sync on Hugging Face.** [HubClient](app/Sources/ConceptCore/Hub/HubClient.swift), [HubClient+Commit](app/Sources/ConceptCore/Hub/HubClient+Commit.swift), [WorldHubSync](app/Sources/ConceptCore/Hub/WorldHubSync.swift), [WorldHubSync+Download](app/Sources/ConceptCore/Hub/WorldHubSync+Download.swift) and [WorldCommitCache](app/Sources/ConceptCore/Hub/WorldCommitCache.swift) add Hugging Face pull requests (`create_pr=1` on preupload and commit, returning the resolved pull request URL), atomic lost-update protection on commits (`expectedParentCommit` checked against the remote head before upload and enforced atomically via `parentCommit` so concurrent changes fail with `HubError.conflict` rather than overwriting), folder-to-repo upload (private datasets by default, keeping `.conceptstudio/` RefPacks and `Cast & World/` reference pictures while excluding `.conceptstudio/reference-assets/sources/` training pictures unless opted in plus hidden and `.partial` files, preserving unrelated author-written remote files such as `Lore/Lanternfall.md` unless explicitly deleted, and skipping unchanged blobs by Git SHA-1 / LFS SHA-256), and exact pinned-commit downloads into a staging folder or offline cache verified byte-for-byte with atomic cleanup on disconnect or digest mismatch. Offline tests ([HubPullRequestAndSyncTests.swift](app/Tests/ConceptCoreTests/HubPullRequestAndSyncTests.swift), [WorldHubSyncTests.swift](app/Tests/ConceptCoreTests/WorldHubSyncTests.swift), [WorldCommitCacheTests.swift](app/Tests/ConceptCoreTests/WorldCommitCacheTests.swift)) verify pull requests, preflight and HTTP 412 race conflicts, privacy and exclusion guards, remote lore preservation/PR updates/explicit deletion, streaming downloads, mid-download disconnects and cancellation, offline cache opening with zero network access, and tamper detection/self-healing; pending PR review and merge, wiring into `WorldLibrary` and the publish UI, live Hugging Face Hub screening, and public release.

**Screening test** · On a clean Mac, watch the short without an account. Open one board, change the reveal, compare saved takes and export a different edit without renting a GPU. A new generation shows its requirements and cost first.

## The Lightricks retrospective

**17 December · City Lights.** The pinned LTX queue returned all twelve takes with sound. The 672 × 384 single-pass rehearsal ran in 53.484 seconds. Using its first and last frames to guide a 1344 × 768 performance took 72.139 seconds. The resulting 17-shot edit exported through Studio at 24 fps with all 1,448 frames. These were direct worker submissions. The [app checks](app/Tests/ConceptStudioTests/LTXServerlessTests.swift) submit frozen drafts to the worker validator and cover reconnect. A live submission from the signed app and a real Pixel enlargement remain to be checked.

> “We spent all morning rehearsing this. Why is he walking in through the fridge?”

[The LTX clip path](app/docs/LTX-RENDER-PLAN.md) supports sound and keyframes. An isolated pair returned 121 frames with stereo audio. The trained adapter loaded and changed pixels but missed the target markings. A mixed H3/LTX edit reopened and exported. A normal managed rental and reliable likeness still need proof.

| Film | The next screening |
| --- | --- |
| **I Have Already Cast These People** | KRA-1547 · F05 adds verified LTX-2.5 identity Hub adapter import and routing in [HubImportedAdapter+LTX.swift](app/Sources/ConceptStudio/Production/HubImportedAdapter+LTX.swift), [HubArtifactImport.swift](app/Sources/ConceptStudio/Production/HubArtifactImport.swift), and [ShotPlanRoutes.swift](app/Sources/ConceptStudio/Production/ShotPlanRoutes.swift): validates LTX-2.5 22B transformer LoRA targets separately from H3 pruned-width checks, pins commit SHA and SHA-256, preserves trigger and provenance, rejects conditioning-only IC-LoRA recipes (such as Ingredients, Layout, or Control) with an explicit reason, exposes compatible adapters on LTX shots while flagging model mismatches before spending, and reuses the retained file and digest check when freezing `LoraLoaderModelOnly`. Offline fixtures cover import, reopen, assignment, freeze, modified files, broken pairs, incompatible families, and IC-LoRA rejection. KRA-1549 · F07 adds offline Cast & World reference sheet assembly, priority-sized layout, crop/order preview, and immutable shot approval in [ShotReferenceSheet.swift](app/Sources/ConceptStudio/Production/ShotReferenceSheet.swift), [ShotReferenceSheetComposer.swift](app/Sources/ConceptStudio/Production/ShotReferenceSheetComposer.swift), and [ShotReferenceSheetView.swift](app/Sources/ConceptStudio/Production/ShotReferenceSheetView.swift): persists content-addressed PNGs, panel maps, wearer mappings, and source digests beside the shot, enforces approved cuts for cast/outfits/props without silently substituting originals or rebuilding after source changes, and leaves H3 RefPack bundles untouched. Offline fixtures ([ShotReferenceSheetTests.swift](app/Tests/ConceptStudioTests/ShotReferenceSheetTests.swift)) verify two people + outfit + plate composition, reordering, reopen pixel/digest parity, L04 50% solo-hero sizing, cut enforcement, and stale/missing source detection. Live proof still owed: import a known-good LTX-2.5 identity header and L04 Ingredients negative control from the Hub, and run the L04/L06 screenings comparing Ingredients panel sizes/order with portrait, turnaround, wardrobe, and room against a trained adapter. |
| **We Rehearsed This Yesterday** | Feed Layout to Render the clean rehearsal and an art-directed opening. Add tracks, pose, depth or edges one at a time. Combine Ingredients and Layout only after the separate takes pass. |
| **She Said That in Icelandic** | Keep a recorded line, the speaker and the pause across a cut. Compare generated speech and audio-driven performance. Try slow motion without changing playback speed. |
| **Could You Step Out of the Picture?** | Use Alpha Gen and Clean Plate to change the set. Check hair, glass, reflections and motion blur. Try a masked repair, a wider frame and a looping book cover. |
| **It Was Raining in the Previous Shot** | Change light, then weather. Keep the buildings straight and the fabric recognisable. |
| **The Restoration of a Film That Never Existed** | Compare a cheap draft, pixel enlargement, the fidelity decoder and tiled refinement against a direct render. Try focus repair, compression cleanup, archive restoration, colour and separate HDR and SDR deliveries. For KRA-1569 · F26 worker support, [weights.txt](pod/images/render/weights.txt), [ltx_serverless.py](pod/scripts/ltx_serverless.py), and [test_graph_contract.py](pod/render/tests/test_graph_contract.py) add the opt-in `ltx-pixel-upscale` weight group (`Lightricks/LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler@0d85601a`, 0.33 GB, separately gated; `ltx,ltx-pixel-upscale` 40.04 GB INT8 or `ltx-bf16,ltx-pixel-upscale` 70.45 GB BF16, triggering `ComfyUI-LTXVideo@ced6bad9` only when selected) plus dedicated queue validation and staging for single-stage LTX drafts (linking 4 INT8/VAE weights on lean `ltx` without IC packs) and Pixel Spatial Upscaler 2× promotions (matched INT8 or BF16 backbone without silent substitution, `latent_downscale_factor=2`, mod-64 doubled target canvas, inline or commit-pinned `.mp4`/`.mov` draft verification, and optional original-audio reuse checks). Offline fixtures ([test_render_boot.py](pod/scripts/tests/test_render_boot.py), [test_ltx_serverless.py](pod/scripts/tests/test_ltx_serverless.py)) and CPU graph-contract checks cover both routes and fail-fast refusals; live L17 screening (cost-per-accepted-take and visual quality vs two-stage render), Hub gate confirmation for `LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler`, digest-pinned render/serverless image rebuild and publish, and template pinning remain owed. |
| **The Projectionist Left Early** | [Managed LTX-only rental](app/Sources/ConceptStudio/CockpitPodRentalProvider.swift) checks the template and image digest before create and resume. For KRA-1550 · F08, [weights.txt](pod/images/render/weights.txt), [fetch-weights.sh](pod/images/render/fetch-weights.sh), [start-comfy.sh](pod/images/render/start-comfy.sh), [ltx-runtime-packs.txt](pod/images/render/ltx-runtime-packs.txt), and [Dockerfile.render](pod/images/Dockerfile.render) add opt-in `ltx-bf16` (70.12 GB standalone / 68.28 GB over `ltx`) and `ltx-ingredients` (1.31 GB, separately gated) groups plus on-demand `ComfyUI-LTXVideo@ced6bad9` loading (LTX-2 Community License, not baked) backed by BSD-3-Clause `colour-science==0.4.6` in `/opt/render-venv`, with corrupt-file cleanup before menu exposure. Offline fixtures ([test_render_boot.py](pod/scripts/tests/test_render_boot.py)) prove ordinary H3 (`base,enhance`, `base`, `all`) and lean `ltx` (5 INT8 files, 39.71 GB) stay untouched without H3/LTX leakage, while `ltx,ltx-ingredients` (41.02 GB INT8 trial), `ltx-bf16,ltx-ingredients` (71.43 GB BF16-only), and `ltx,ltx-bf16,ltx-ingredients` (109.30 GB deduplicated VAEs) stage exact verified files and IC nodes; CI checks CPU node registration on the built image. The pinned private template cold-booted on a 96 GB card with the five INT8 recipe files, no H3 fetches and an armed guard. The synthetic clip downloaded to the Mac. The separate Ingredients gate, BF16 headroom, 32 GB offload and L04/L05 screenings remain open. |
| **The Queue After Closing** | [Studio’s LTX text route](app/Tests/ConceptStudioTests/LTXServerlessTests.swift) has its own queue. Offline checks feed the serialized Kitchen request into the Python worker and simulate one submission across reconnect, a lost ID, cancellation, wrong revision and denied access. The fixture checks that Studio stores the cache read token before creating the template and passes only a secret reference. The synthetic text screening used the pinned cache and delivered audio. Studio-initiated first use and final billing still need checking. F53 shows the frozen first and optional last frame with an execution estimate. Both serialized fixtures pass worker validation and reopen with the same ordered digests. Screen both on cold and warm workers before activation. F54 accepts one [imported identity checkpoint](app/Tests/ConceptStudioTests/HubArtifactImportLTXTests.swift) from a Hub commit. Reopening and replay keep the same hash and strength. The offline worker stages the verified bytes twice for each recipe and rejects changes. Compare a real adapter against the managed pod in L06 and L24. For KRA-1550 · F08, [ltx_serverless.py](pod/scripts/ltx_serverless.py) and [Dockerfile.serverless-ltx](pod/images/Dockerfile.serverless-ltx) (now linted in `render.yml`) also validate and stage explicit BF16 or INT8-trial Ingredients 2.5 payloads against pinned cached weights and `--ltx-runtime-packs-only` without silent precision substitution or 2.3 adapters ([test_ltx_serverless.py](pod/scripts/tests/test_ltx_serverless.py)); ordinary clips remain lean on the five INT8 weights. Multi-repo volume caching, IC timings and L04/L24 screenings remain owed; Layout remains separate. |

## The MiniMax masterclass

> “The cup is also an actor.”

**The same dive in three worlds** · [Restyle](app/Sources/ConceptStudio/Production/TakeRestyle.swift) starts a separate draft from a chosen original H3 take. Describe the new medium, review the cast and style references, then use the usual render review. A silent [Canny guide](app/Sources/ShotsMedia/RestyleEdges.swift) carries the source outlines. The draft pins the source movie, seed and full duration and drops the old opening and closing pictures. [Local tests](app/Tests/ConceptStudioTests/TakeRestyleTests.swift) exercise a 124-frame movie, guide retention, reopening the plan, rejection of a changed duration and preservation of the edit. A separate Lanternfall experiment used edges and a painted reference to change the look of Pooft's dive. The app still needs a live screening with the same source. Compare the edge guide to depth and combinations of cast references and a dedicated style adapter. Watch the paws leave the gunwale, the timing of the splash and the turn of Amara's head.

**A voice before the first frame** · The Lanternfall casting trial established three roles, 40 named voices per role and a dry master for each reading. Native voice casting now lives under Cast & World ([VoiceCastingView.swift](app/Sources/ConceptStudio/Production/VoiceCastingView.swift), [VoiceCastingAuditionDesk.swift](app/Sources/ConceptStudio/Production/VoiceCastingAuditionDesk.swift), [VoiceCastingPanels.swift](app/Sources/ConceptStudio/Production/VoiceCastingPanels.swift), [VoiceCastingAsset.swift](app/Sources/ConceptStudio/Production/VoiceCastingAsset.swift), [VoiceCastingPlayer.swift](app/Sources/ConceptStudio/Production/VoiceCastingPlayer.swift), [VoiceCastingTransfer.swift](app/Sources/ConceptStudio/Production/VoiceCastingTransfer.swift), and [VoiceCastingClient.swift](app/Sources/ConceptCore/ModelClient/VoiceCastingClient.swift)): Settings persists one **Voice casting** visibility control (`Enabled` default, `Advanced only` obeying `Advanced user`, or `Disabled`) that removes casting controls from every entry point when hidden while keeping saved cast data, approvals, projects and playback outside casting intact. Each character role stores audition lines, direction and language (forwarded to both providers), a per-role shortlist, a chosen voice independent of a specific approved performance, and portable recordings (original audio bytes, line text, direction, voice ID, provider, requested and returned model, API version, language, timestamp, audio format, BS.1770 loudness and SHA-256 digest) with local audio/JSON import and export (preserving chosen voice, mapped approval, shortlists and choice-only or shortlist-only bundles, supporting folder import and requesting containing-folder sandbox grants for standalone JSON imports, prepared off-project before committing to live state), matched −16 LUFS playback comparison with completed-take replay rescheduling and synchronized take-switching, next/previous/autoplay stepping, cancellation propagation through loudness measurement, read-only and offline demo guards, and existing Keychain OpenAI/Gemini key paths (full-size `gpt-realtime-2.1` refusing Mini or silent fallbacks, and Gemini `gemini-3.8-flash-tts`). Offline fixtures ([VoiceCastingClientTests.swift](app/Tests/ConceptCoreTests/VoiceCastingClientTests.swift), [VoiceCastingTests.swift](app/Tests/ConceptStudioTests/VoiceCastingTests.swift), [VoiceCastingUITests.swift](app/Tests/ConceptStudioTests/VoiceCastingUITests.swift), [VoiceCastingReviewFixesTests.swift](app/Tests/ConceptStudioTests/VoiceCastingReviewFixesTests.swift)) verify provider contracts, language forwarding, Mini/fallback refusal, loudness matching, replay after completion, cancellation propagation, project relocation/reopen/copy, local import/export digest and bundle decision restoration, concurrent live-project merge, read-only/demo guards, and hosted Cast & World visibility; pending PR merge and not yet screened live against real OpenAI/Gemini accounts or publicly released. Still owed: live provider screening in the app, and comparing dialogue supplied before generation with a post-production replacement on the same shot.

**Move the cue, keep the camera rolling** · [Advanced beat cues](app/Sources/ConceptStudio/Production/ShotBeatTiming.swift) guide the prompt writer without changing the shot length or sampling windows. A 36 s fixture requests frames 270 and 601. All 22 stagger phases keep the same prompt assignments and video spans as even spacing. Frame-accurate hand-overs remain unproven. The optional frozen hand-over repeats early steps for abrupt joins. It stays off by default. H12 still needs playback with sound and a cost and timeout comparison. Independently sized windows need a separate check.

**F36 · Inside the shot.** Pick a still, movement, sound or paired span from Cast & World for one managed H3 window. The reviewed source and start frame survive reopening. A 209-frame fixture places 22 frames at 96 and CPU checks cover picture and audio offsets. Reject overflow, unsupported nodes, serverless and long windows before submission. Still owed — H05/H06 on a matching worker and X03 across a seam before enabling longer takes.

**Everybody Stand Exactly Where I Put You** · Compare first, last and paired FL2VA keys against the unbound paper boat. Staging previews and sends one pose or layout pass. [A 22-frame kitchen fixture](app/Tests/ConceptStudioTests/ShotRevealTests.swift) freezes both, checks different digests, verifies Follow off and reopens the original boxes after staging changes. Compare control off, pose and boxes on real FL2VA and Ref2VA runs before choosing a default other than pose. Try Union with contours, lines, depth or a drawing for the cup. Anchor picture or sound at contact. Keep cast numbering and visibility legible through long-take overlaps. KRA-1606 · F64 adds non-blocking H3 prompt-reference usage inspection in [ShotReferenceUsage.swift](app/Sources/ShotsMedia/ShotReferenceUsage.swift) and [ShotCastStep.swift](app/Sources/ConceptStudio/Production/ShotCastStep.swift), showing each active RefPack group’s global native labels, named subject or wearer, media role, action/sound participation (including Setup’s shared soundscape and music fields) vs definition/companion status, and retention consequences (qualified on final per-window prompts for long takes) without blocking renders or rewriting prose; offline fixtures verify wearer reassignments, unused rooms, movement videos, companion audio, Setup soundscape/music tags, and frozen-group parity, while live H02/H04/H12 screenings still remain owed.

**Edit It, Continue It, or Just Copy the Walk** · KRA-1580 · F37 lets each shot choose what an assigned motion or video asset is for: guide the movement, edit the clip, or continue from its end. The choice sits on [the shot's assignment](app/Sources/ConceptStudio/Production/ShotRouteEditor.swift), so the asset and its description stay the same. [Both H3 prompt writers](app/Sources/ShotsMedia/ShotVideoReference.swift) get the use, labels, clip length and frames sent as structured facts. For an edit or a continuation the prompt model writes the definitions, summary and retention text, and anything the director wrote is kept. The app adds no wording of its own. The clip's sound stays a reference. A missing clip, two source clips, a continuation from a clip longer than the take, or a summary that names the wrong task or the wrong clip stops the take before it is queued. [Fixtures](app/Tests/ConceptStudioTests/ShotClipUseTests.swift) send one clip three ways. Still to do: the matched H04 and X01 renders, which decide how well each use holds movement and how much clothing or mouth movement leaks. Continuing or editing across several long-take windows is untested.

**Say the Magic Words** · The four choices in [Setup’s Style menu](app/Sources/ConceptStudio/Production/ShotPlanPrompt.swift) are now Photorealistic, East Asian realism, 3D CG and Cinematic CG, the names on the [Singularity model card](https://huggingface.co/WarmBloodAban/Minimax-h3_Singularity). Each puts that card’s suggested keywords in the style field, word for word. Before, the menu sent our own paraphrases, including on every new shot, which starts as Photorealistic. A shot saved earlier keeps its old wording, shown in the menu, until a style is picked again. Local tests check that a new shot freezes the new wording into its take and that LTX prompts leave it out. Still owed — a matched render of the four styles with one cast RefPack, to see how far the words can move a character away from the look of the reference pictures.

**Who’s in the fast lane?** · [F57](app/Sources/ConceptStudio/Production/ShotSpeedFit.swift) compares the actual speed weight with the shot’s H3 checkpoint. The bundled Turbo 8 weight targets FL2VA and Pika Flex targets Ref2VA. The fixture adds two packs and removes the last one, checks Custom and Full, and keeps the cast adapter intact. Unrecognised weights have unknown fit. H03 and H15 still need matched timing, quality and identity comparisons.

**Six Steps to Get There, Three to Make It Pretty** · Reuse one Pika Flex draft after latent enlargement. Compare partial denoise with the speed adapter attached and removed, holding the identity adapter fixed. Count the actual steps and report the cost per keeper. The title is a wager. The refinement schedule stays an experiment.

**F43 · Refine without speed adapter.** Keep the original take and its retained latent. The optional second pass drops only the speed adapter and uses eight Euler/simple steps at 0.25 denoise. Swift, [ClipLoops](pod/render/tests/cliploops/test_cockpit_lazy_model.py), [render graph contract](pod/render/tests/test_graph_contract.py), and [render_serverless.py](pod/scripts/tests/test_render_serverless.py) fixtures verify `MMH3SpeedPreset` skips `LoraLoaderModelOnly` while preserving sigma shift and cast adapters across Pika Flex 6-step, Turbo 4-step, and Turbo 8-step parents through `handler()` and rejects unaccelerated sources or altered schedules. The new H3 image is pinned. The speed-free switch stays off pending matched runs. Still owed on H15 D/E/F — compare motion, likeness and cost from the same draft before choosing any default.

**Attention and precision** · The running Advanced Setup view showed NAG, FETA and seed but lacked attention controls. [Shot Setup](app/Sources/ConceptStudio/Production/ShotSetupStep.swift) now exposes the existing H3 fields for Sol, Flex, Sage, INT8 and loader precision under Advanced. A hosted view checks Sol → Flex → dense and reopens the plan before checking the generated nodes. Sol still starts at 0.20. The managed worker ships SageAttention3 only. Saved Sage 2 choices fail before prompt writing or queueing when the patch is active. Inspect the actual worker’s kernels and screen a matched render before changing any default.

**Keep the original sleeve** · Advanced region repair adjusts the [inward feather](app/Sources/ConceptStudio/Production/RepairRegion.swift) in source pixels. A hard edge, a one-pixel fade and the automatic blend keep the exterior unchanged. Reopening and retrying use the same mask. Screen the edge in motion. A temporal ramp on the worker would extend beyond the approved marks and needs a separate check.

**A smaller screen test** · In Advanced, a long H3 shot offers a separate five-second draft at a quarter of the requested megapixels. Setup shows the actual rounded size. The ordinary screen test keeps the original resolution. A [36-second scene](app/Tests/ConceptStudioTests/ShotWardrobePromptTests.swift) at 1024 × 576 reopened with the 512 × 288 test beside it, the same three references in the request and no change to the cut. Compare both drafts on a worker before judging the savings or the cloth.

**Where Did You Put the Knobs?** · Check the running app before adding controls. Trace each useful H3Forge and ClipLoops setting into a frozen request. Keep ordinary shot direction simple. Put missing controls in Advanced, including unequal beat lengths and handovers, painted repair keys, audio repair, draft quality, refinement and finishing. NAG strength and FETA weight already have controls. Check the actual effect of each.

**Screening test** · Open the same shot in Studio and an inspectable Cockpit workflow. Compare the effective dimensions, frame count, seeds, LoRAs, speed preset, guidance and guides at Generate. A direct ComfyUI node probe tests the model. Only a pass through the production nodes tests the product.

## International co-productions

### The Window on the Way Back · Blender ↔ Blockout
*City Lights · Proposed*

> “I blocked Nora on the roof here. Let me animate her hand in Blender and bring the shot back without moving the window.”

Today [Blockout imports its own project JSON](app/Sources/ConceptStudio/Shots/Model/ShotsSceneActions.swift) and [image plates](app/Sources/ConceptStudio/Shots/Plates/ShotsPlateSection.swift). A shot can now [go to Blender](app/Sources/ShotsMedia/BlenderExporter.swift). Bringing it back is still planned.

**The outward leg.** **Export shot for Blender…** in Blockout, or `shots-export --blender`, writes [a USD layer](app/Sources/ShotsMedia/ShotUSD.swift) with the set, named stand-ins and their Studio IDs, camera path, lens, sensor crop, metres and 24 fps. USD has no place for cues, frame size or guide audio in Blender, so [a setup script](app/Sources/ShotsMedia/Resources/Blender/set-up-in-blender.py) adds them in a new scene, keys the motion so it can be edited, and puts a plate behind a camera that never moves. The app is sandboxed and cannot start Blender with the script, so the animator runs it once. [Tests](app/Tests/ShotsMediaTests/BlenderExportTests.swift) set up a zooming, rolling shot with a squad in Blender 5.3.1 and find every body part within a hundredth of a pixel of Blockout. CI has no Blender and checks the layer with Apple's USD reader. Not tried: other Blender versions, listening to the cue in Blender, and a real scene. Lights and character rigs do not travel.

1. **Send to Blender.** Built, not yet screened on a real scene. Export the selected shot with the set, named stand-ins, camera path, lens and sensor, framing, units, frame range and rate. Include cue markers and guide audio so the animator can hear the downbeat.
2. **Bring back to ConceptStudio.** Accept a Blender-originated scene or an edited shot. Bring back the evaluated camera and object motion, then character poses, lights and timing. Match returning actors to the existing cast. Let the director preview changes before applying them and keep approved takes intact.
3. **Direct the performance.** Use the returned motion to make pose and layout guides. Accept aligned depth, masks and rendered reference footage for shots that need them. Show which parts of the scene came across and flag unsupported elements.

**Screening test** · Start in Blockout with a moving camera. Animate Nora touching a particular window in Blender. Reopen in Studio and overlay the two views at the beginning, contact frame and end. Her fingertip must meet the same pane on the same musical cue. Change the lens in Studio and send it back. Check framing, scale, handedness, frame count and audio sync, with one Nora, one camera and the original take still playable. Repeat with a shot created in Blender.

**I'll Have What She's Having** · Play the approved LTX take beside an H3 edit, an H3 motion reference and a version given only extracted structure. Does the new actor inherit the stand-in’s coat? Try a short insert through a long-take overlap. Carry a frame, matte, performance or soundtrack into another shot with its source intact.

**Keep the Eyebrow** · Compare a conventional composite with H3 Union source and mask, moving-mask repair and ReFrame. Change the background, then the performer, then only the jacket. Measure changes outside the mask and listen to the original track. If the composite wins, use it.

**F39 · Mend the moving cuff.** KRA-1582. A region repair can follow the [approved moving mask](app/Sources/ConceptStudio/Production/MovingRepairMask.swift) over its exact frames on a managed H3 pod. A retry uses the saved mask even if the director has drawn a new one. [Studio](app/Tests/ConceptStudioTests/MovingRepairMaskTests.swift) reopened twelve frames with the protected hand and corrected edge intact. [Forge](pod/render/custom_nodes/ComfyUI-H3Forge/tests/test_renoise.py) rejected a truncated animation and reordered masks on CPU. [test_graph_contract.py](pod/render/tests/test_graph_contract.py) now verifies the repair graph and `H3ForgeRenoiseWindow.mask_sha256` on the built CPU image, and [render_serverless.py](pod/scripts/render_serverless.py) validates 64-hex `mask_sha256` plus intact multi-frame APNG headers/frame counts before ComfyUI starts (refusing static frame-0 reuse, bad dimensions, and truncated masks while leaving static box repair unchanged; [test_render_serverless.py](pod/scripts/tests/test_render_serverless.py)). A local ComfyUI check preserved the outside pixels before encoding and copied the original sound byte for byte. Both worker images are published. Still owed — confirm the serverless repair path and screen garment edges and hand movement in H11 and X06.

**First joint screening** · Verify the rehearsal itself at 24 fps before judging a model. In a 209-frame wide take, look for the entrance at 24, the stop at 96, contact at 160 and the slide at 168. Aim for three marks within four frames with both actors, both cups and the room intact. Give every text-only control the same explicit marks when testing timing. The earlier 175-frame replay ends too soon to judge the completed slide.

## Shorts

| Film | Where it stands | Screening test |
| --- | --- | --- |
| **I Said That One Comes First** | [On main](https://github.com/RationallyPrime/concept-studio/pull/280). A shot added to Edit now takes its Blockout order and length. Changes made in Edit afterwards stay. Fixture tests cover reopening, undo and redo, repeats and a 48 fps take. Still to do: try it by hand in the app on a real scene, then release it. | In Blockout, move a shot earlier and halve it. Add it in Edit, reopen the project and play the cut. Then trim it in Edit, change Blockout again and check that the Edit trim survives. |
| **The Extra in the Bathroom** | H3 Cast offers [Check shot wording](app/Sources/ConceptStudio/Production/ShotWordingCheck.swift) beside the unused-reference list. On request, the Prompt model compares text only. The app verifies both quotes against the shot and named reference, and leaves the decision to the director. Offline replies catch the wrong room and reject invented wording. Live model judgement and individual beat attribution still need screening. | A director attaches a location and accidentally writes a different room into the shot. Highlight the conflicting words and any unused reference in that beat. Let deliberate overrides stand. |
| **The Lights Went Out in Makeup** | [#255](https://github.com/RationallyPrime/concept-studio/pull/255) gives the picture generator and markup editor a consistent background. The regression check samples both sheets over a black window. | Open both sheets from Cast & World in Dark Mode. Read the direction, price and progress without changing the Mac’s appearance. Repeat in Light Mode. |
| **The Mannequin's Revenge** | [Media checks exist](app/Sources/ConceptStudio/RefPackMediaPrep.swift). [Mac image editing and generation](app/docs/IMAGE-GENERATION-PLAN.md). Dataset imports in [StudioProjectImport.swift](app/Sources/ConceptStudio/StudioProjectImport.swift) preserve existing `PictureReceipt` (`.ai.json`) sidecars across normalization, collision renaming, orphan-stem reservation and rollback without touching non-receipt files, and [MediaViewerDetails.swift](app/Sources/ConceptStudio/MediaViewerDetails.swift) displays AI picture provenance in the viewer instead of reporting an unrecorded source (verified offline in [MediaViewerTests.swift](app/Tests/ConceptStudioTests/MediaViewerTests.swift); live end-to-end screening in the app remains owed). | From Cast & World, dress a neutral wearer, clean a plate and review the originals beside the edits. Carry the same action into shot frames, blockouts and training pictures. Warn about changed faces. Mark generated edits in the app and leave exported pixels clean. |
| **The Most Expensive Bad Haircut in Iceland** | Long takes can open a [five-second screen test](app/Sources/ConceptStudio/Production/TakeSettings.swift) at the end of the scene. The editable shot shares the cast, wardrobe and room. Review the words and the normal render quote before spending. | [Reopened a 36-second fixture](app/Tests/ConceptStudioTests/ShotWardrobePromptTests.swift), froze the short request with the same three RefPacks, verified the original cut and undid the draft. Still to screen — a real short take, an outfit correction on the shared asset and the corrected long take. |
| **A Second Opinion** | [Setup](app/Sources/ConceptStudio/Production/ShotRequirements.swift) shows the effective recipe, incompatible cast, frames, prompt and setup together. Switching models keeps the production default, guide marks and requested timing. [File tests](app/Tests/ConceptStudioTests/ShotRequirementsTests.swift) reopen the 362-frame H3 cut after switching to LTX and back. Decoder tests cover all 32 LTX lengths through H3, reopen and return, with and without late marks. | Try the same switch in a running mixed production. Follow each correction into its editor, verify access and compare the submitted graph on a real worker. |
| **The Dragon Has Lost Its Passenger** | [Rig proposal](app/docs/shots/proposals/dragon-rig.md) | Bank a fifteen-metre dragon over Reykjavík. The rider stays on its back in the viewport and the exported guides. Check the silhouette from the street. |
| **Your Reference Isn't on the Guest List** | [Private publication on main](https://github.com/RationallyPrime/concept-studio/pull/212). The [render route](app/Sources/ConceptStudio/Production/HubTake.swift) resolves adapters and RefPack sources on the Hub. Small keyframes and pose clips can travel inline. | Build a local pack and render without visiting the Hub. Show what will leave the Mac, how many bytes and which private dataset. Offer manual publication too. Reuse the pinned files for H3 Image and video. |
| **Postcards from Step 500** | [Checkpoint grid and selection](https://github.com/RationallyPrime/concept-studio/pull/229) are on main. [Sample cost](https://github.com/RationallyPrime/concept-studio/pull/251) was measured for one fitting setup. | Watch the same prompts at each save. Pick a checkpoint visually and stop the rental when the face arrives. [See the contact sheet below.](#postcards-from-step-500) |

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

## The restoration department

*Second Call left a few reels on the cutting-room floor. Some of them are the only copy.*

| Work | What closes it |
| --- | --- |
| **From rehearsal to the cut** | Play the kitchen edit on a real project after a trim, undo and reopen. Include a 48 fps take and a second placement with a different trim. Check the director’s later decisions in Edit survive a change to the rehearsal. |
| **The Escape Artist** | Escape now ends a drag in the shot camera. Before, moving on and letting go still moved the actor. A nudge or another selection ends it too, and the scene view already behaved. Two camera marks at the same time now reach the prompt writer as a [cut](app/Sources/ShotsMedia/CameraLegCuts.swift). Before, the facts called the shot one long hold, or a fast pan or zoom. A focus distance reaches it as [what is sharp, and when](app/Sources/ShotsMedia/CameraFocus.swift). Before, it was dropped. With RefPacks, the automatic summary [names only the cast and place](app/Sources/ShotsMedia/ShotPromptReferences.swift). It no longer calls every prompt one continuous shot. [Fixtures](app/Tests/ShotsMediaTests/CameraIntentTests.swift) only. Still to do: try the drag by hand, read a live model’s prompt for a cut and a focus pull, and check the take. The preview does not blur what is out of focus. |
| **Use these settings** | [On main](https://github.com/RationallyPrime/concept-studio/pull/290): a take’s **Use these settings** button opens a new shot with that take’s camera, staging, frames, text, model, seed, cast and adapters. Anything missing is listed, and nothing is rendered. Takes now keep their camera and staging; older takes borrow them from the shot and say so. Fixture tests only. Still to do: try it on real takes. The original brief: make an editable draft from the chosen take with the original inputs, camera, model, seeds and adapters. Surface missing bytes. Do no paid work until the director submits. Keep internal metadata. Verify [delivery copies](https://github.com/RationallyPrime/concept-studio/pull/267) import in Final Cut or Resolve without access to originals. |
| **Dress the Set, Then Roll** | [On main](https://github.com/RationallyPrime/concept-studio/pull/295): styling the rehearsal’s first frame into an opening picture now shows the base and the result side by side, starts in the shot’s own shape, and warns when the staging has changed since the picture was made. A recorded reply is followed into the LTX start frame. Still to do: style a real rehearsal with a live provider and check that the pose and framing hold. |
| **I'm Keeping That Bit** | [On main](https://github.com/RationallyPrime/concept-studio/pull/291): Take review can save the frame in view, the marked movement without its sound, or the marked sound as a new Cast & World asset. Each keeps its take, frame range and movie hash. Saving the same part twice points to the asset that already has it. Nothing is built or uploaded. Fixture tests cover exact frames and samples, missing sound and a changed movie. Still to do: save from a real take, build a pack from it and compare the result. |
| **Who Is in Which Window** | [On main](https://github.com/RationallyPrime/concept-studio/pull/300): Setup shows what each window of an H3 long take covers before rendering: its frames, overlaps, first or last key, blocking guide and token counts. Which references a window uses is known only once its beats are written, so those come from an earlier take made with the same settings. Fixtures match the frozen take. Still to do: compare the panel with the window trace of a real long take. |
| **The Coat Came Back** | An outfit removed from a shot and added back in Blockout now [starts with a new assignment](https://github.com/RationallyPrime/concept-studio/pull/282). The old wearer, strength and build stay gone after reopening and redo, and undo still restores them. File-level tests cover this, including a blocked save. Try it by hand in the next signed build. A photo edit [already reopens from its original](app/Tests/ConceptStudioTests/PhotoEditingTests.swift), and undo restores the file. Hashing was measured: about 110 ms for 200 MB on one Mac. Edit hashes each chosen movie at most once per refresh, off the main thread, so it stays. The Cast step’s [reference sheet row](app/Sources/ConceptStudio/Production/ShotReferenceSheetView.swift) hashed the sheet and every panel picture on each redraw. It now checks when the scene, cast or assets change. No check was removed. |
| **Don't Quit on Me** | [Quit confirmation](https://github.com/RationallyPrime/concept-studio/pull/284) covers uploads and sign-in. [Interrupted RefPack builds](app/docs/SERVERLESS-PLAN.md#job-transport) leave a durable queue entry. Fixtures cover lost replies, cancellation and reopening with and without a job ID. If RunPod no longer lists the job, Check job asks for confirmation before freeing the queue. The partial output stream cannot resume. Verify a real interruption, cancellation and signed-app quit with one job and no duplicate charge. |
| **Leave Nothing in the Rental** | New training and agent GPUs use [temporary storage](app/Sources/ConceptStudio/GPU/GPUWorkspace+TemporaryStorage.swift) unless the person picks a network volume. Nothing is billed after a stop. Each finished checkpoint goes to the Mac or is matched by checksum in the Hugging Face repository while training continues. A requested stop saves the newest one first; spending limits stop on time. Stopping H3 Lab from Rental recovery names uncollected takes first. Proved on fixtures: the create request, a limit mid-run, a half-written checkpoint, an upload the pod never made, a pod that stopped itself. Older rentals keep their disk. Still owed, live: rent one live GPU and read back that it has no persistent disk. Check that RunPod accepts a 350 GB container disk. Let a limit stop a run with the Mac awake, then asleep, and open the checkpoint that survived. |
| **Two Doors, One Photograph** | [Photos](app/Sources/ConceptStudio/StudioPhotoImport.swift) and disk use the same upright PNG conversion for HEIC. A rotated fixture checks matching bytes, size and repeat import. Check a real iCloud original through the picker and album browser, verify Dark Mode [picture sheets](https://github.com/RationallyPrime/concept-studio/pull/255) and confirm the notice on an installed upgrade. A change to either document version brings back Before you start. Fixtures cover privacy-only revisions, retaining either sharing choice and withholding reports until Continue. |
| **One Last Fitting** | Warm-pod checkpoint comparison now sits directly beside the [checkpoint sheet](#postcards-from-step-500) in [SampleGridView.swift](app/Sources/ConceptStudio/GPU/SampleGridView.swift) and [GPUWorkspace+WarmComparison.swift](app/Sources/ConceptStudio/GPU/GPUWorkspace+WarmComparison.swift): compares the selected pod or local Mac checkpoint (including `_kept/` copies) against the base on the active training GPU with 1–2 prompts and 1–2 seeds, no second rental, and no compulsory Hugging Face upload or Hub fallback, while showing matched `Base model` vs `With LoRA` prints right under the sheet. MiniMax H3 Image stays checked separately and unconnected in `model-table.json` with an explicit training-adapter notice in Studio, while `arch_generate` in [generate_results.py](pod/scripts/generate_results.py) strips `assistant_lora_path` / `inference_lora_path` / `lora_path` on both arms so frozen training adapters cannot leak into inference. Offline Swift ([WarmCheckpointComparisonTests.swift](app/Tests/ConceptStudioTests/WarmCheckpointComparisonTests.swift)) and Python ([test_generate_results.py](pod/scripts/tests/test_generate_results.py)) checks pass; live GPU verification on a real warm training pod and a separate live GPU check of H3 Image 6-step inference without Ostris’s training adapter remain owed before connecting H3 Image. KRA-1587 · F44 adds offline matched held-out LTX-2.5 identity clip review in [LTXIdentityComparison.swift](app/Sources/ConceptStudio/GPU/LTXIdentityComparison.swift), [LTXIdentityComparisonPlanner.swift](app/Sources/ConceptStudio/GPU/LTXIdentityComparisonPlanner.swift), [LTXIdentityComparisonView.swift](app/Sources/ConceptStudio/GPU/LTXIdentityComparisonView.swift), and [GenerationView.swift](app/Sources/ConceptStudio/GPU/GenerationView.swift): freezes aligned `LTXClip.graph` off, on, and no-trigger controls per seed with explicit billable clip counts before any scheduling, imports clips under opaque presentation codes without disclosing treatment labels or filenames before reveal, refuses conclusive verdicts until all required clips are recorded, digest-verified, and backed by verified training provenance (re-validating on reopen), keeps automated similarity scores separate from the human decision, refuses exact training-file reuse as unseen evidence, and never auto-starts paid runs. Offline fixtures ([LTXIdentityComparisonTests.swift](app/Tests/ConceptStudioTests/LTXIdentityComparisonTests.swift)) verify control alignment, opaque clip import, blind evidence status, verdict gating and reopen downgrade, repeatable reveal and checkpoint digest, separate human verdict vs automated scores, and training-file refusal; live L06 held-out renders on an authorized LTX training checkpoint remain owed. |
| **In the machine room** | [The Blockout comparison](https://github.com/RationallyPrime/concept-studio/pull/279) found byte-identical frames, warnings and paths across 401 shots. Verify playback of a saved scene in the next signed build. Keep podtrace for a dedicated decision. Check the FlashInfer boot-order change on a fresh pod and exercise updated node packs in ordinary work before changing kit pins. [Tool pins, 21 December](https://github.com/RationallyPrime/concept-studio/pull/371): uv 0.14.0, ruff 0.17.8, ty 1.5.0 and mise 2026.12.14. On Linux, pytest, ruff and ty pass with no new diagnostics in pod/agent, pod/podctl, pod/trace and pod/scripts. The pod CI jobs pass too. SwiftFormat stays at 0.64.7: in 0.64.8, redundantMemberwiseInit would delete `RepairMask`'s explicit init, and the synthesized init that replaces it is private because of a `private(set)` property. Still owed: the macOS swift job on these pins, and lifting the SwiftFormat hold once a fixed release ships. |

## The projection booth

### One More Take Before the Light Goes · Specialised inference on Blackwell

> “Can we see the next take while everyone still remembers what to change?”

**Planned · [Benchmark plan](app/docs/BLACKWELL-RUNTIME.md).** Keep the same H3 and LTX-2.5 shot controls, sound and saved take. Measure from Render to a playable movie on the Mac. Keep any repeatable speedup at equal quality, including small wins. Compare the bill per accepted second separately.

The [December worker screening](app/docs/SERVERLESS-RENDER.md#16-december-2026--worker-screening) returned the same LTX movie twice. The repeat spent 25.29 of 55.80 execution seconds staging. Start by tracing the weight checks. H3 Ref2VA spent only 0.006 seconds staging its different shot. Profile its model load and sampler separately.

**Screenings.** First isolate staging and process startup. Then compare resident Comfy with a specialised runner using the same checkpoint, first for LTX text and then H3 FL2VA. Change kernels, memory placement and precision separately. Try the 48 GB partition and whole 48 or 72 GB cards against the current 96 GB route. Check a second project after a cancelled take for leaked state, reopen the saved edit and compare motion and audio blind. Extend to Ref2VA and advanced controls as each path earns coverage. No runtime change has shipped from this study.

### Current work

**17 December · Open the edit from Terminal.** During City Lights the signed app denied access to a production in Movies that the development build opened. [Inspect and export](app/Sources/ConceptStudio/Production/ProductionCommand.swift) now reuse the exact project's saved folder grant while the command runs. The manual exports inside that grant. The project survived an inspect and full 1,448-frame export in development. Repeat with a fresh grant in the next signed installation.

**Photo review.** [Text detection](app/Sources/ConceptStudio/VisionInspector.swift) confirms fast results with accurate recognition before warning about lettering. The manual shows the complete 24-photo collection.

**Where’s the manual?** In release builds, Help → ConceptStudio Help → User manual opens the illustrated guide offline. Download City Lights from the guide for two scenes and five practice clips. The three Arrival framings use a single photograph. Replace them with distinct performances when approved footage is available. The [release build](scripts/build-manual.sh) checks the walkthrough’s control names, opens City Lights, captures 18 native figures, and runs Pandoc before signing. Review [changed figures](app/docs/RUNNING.md#illustrated-help-in-release-builds) before publication. A local comparison picked up the new Setup screens, Blockout and the Compute clock. The first published bundle with the guide establishes the baseline.

**The first five seconds.** [Setup](app/Sources/ConceptStudio/Production/ShotSetupStep.swift) starts with the shot name, framing, timing and direction. Finish setup opens the existing account checklist. Turn on Advanced for model selection, run fields, megapixels, speed and recipe details. Saved settings survive a toggle. Verified the first shot and a rooftop shot in native previews, plus 62 focused tests. Try the handoff from rehearsal to a paid take with a new filmmaker.

**One ticket, please** · Keep the bring-your-own-account path. For the proposed managed service, let a newcomer see a price, pay and make a first film without acquiring provider credentials. Show the charge, unsuccessful attempts and recovery. Prove isolation between customers, model access, billing reconciliation and delivery before offering the service. Explain any referral benefit separately from the user's direct provider bill.

*Things that have to work at two in the morning, when the director has gone to bed.*

| On the call sheet | Still owed |
| --- | --- |
| **One fresh Mac** | [Unified film setup](https://github.com/RationallyPrime/concept-studio/pull/268), [access rechecks](https://github.com/RationallyPrime/concept-studio/pull/275) and [RefPack descriptions and voice](https://github.com/RationallyPrime/concept-studio/pull/210) have merged. The walkthrough used fixtures. Try a real missing key, gated model, first upload and first take under a separate tester account. Training and Cloud GPU now open the same account sheet. Offline checks distinguish local data from published data, verify gated model access with the training credential and leave the rendering token alone. Repeat with a separate tester and a real gated model before renting. |
| **One sleeping Mac** | A [Secure Cloud training pod](https://github.com/RationallyPrime/concept-studio/pull/252) refused new work and stopped itself with its cap already reached. Crossing a future cap mid-run still needs a live check. Complete the [beta rental checks](app/docs/BETA-PLAN.md#b4--guard-checks-in-the-gpu-acceptance-session-s) on training and production images. Quit, disconnect, close the lid, extend a rental and hit a cap. Verify provider state and reopen the finished work. |
| **Two signed builds** | [Test the updater](app/docs/APP-STATUS.md) across an actual upgrade, including a cancelled quit during a rental. Verify projects, Keychain access, the reporting choice and first-use notices after relaunch. |
| **One cold queue** | [Both H3 routes have rendered](app/docs/SERVERLESS-RENDER.md). Repeat from the installed app with a new account setup. Use [Paper Ferry](app/docs/SERVERLESS-RENDER.md#twenty-seconds-on-the-queue-and-a-pod) as the warm comparison. Report queue, startup, execution, download and actual charge separately. Check 96 GB first, then measure smaller viable pools. |
| **One crash with an audience** | Verify the [beta reporting path](app/docs/BETA-PLAN.md) with a test crash. Check the symbolicated report, confirm that private project content stayed home and repeat with sharing disabled. Decide the public default before release. |
| **The take outlives the scene** | [On main](https://github.com/RationallyPrime/concept-studio/pull/288). If a scene's planning file is damaged while a paid take is still rendering, Compute now collects that take into its own folder and says where it is. It appears in its shot once the file is restored. Nothing is submitted twice, and a job without a confirmed ID still shows as possibly billing. Fixture tests only. Still to do: repeat it with a real serverless take. |
| **One old yardstick** | The Blockout comparison mode and its scripts are retired in [#279](https://github.com/RationallyPrime/concept-studio/pull/279). Before and after, 401 shots gave identical frames, warnings and paths. Importing Blockout projects stays. Still to do: open an existing scene in the next signed build and play it through. |
| **One very large RefPack** | A [local transport comparison](app/docs/SERVERLESS-PLAN.md#oversized-inputs) recovered identical bytes through a simulated Hub reader. The build worker only accepts inline media today. Still owed — explicit consent for the prepared source files, a private transfer with a separate read credential and the same byte check on a real build. |
| **One clean worker** | [Saved shots, replay and Cockpit](app/Tests/ConceptStudioTests/StockSamplingTests.swift) now flag `res_2s` and `beta57` before managed work can incur a charge. An external server may still offer them. Check the actual sampler inventory on a fresh image before adding RES4LYF to the stock choices. |
| **One feed that answers** | The private 0.9 build has no public updater. Check the [release script](scripts/publish-release.sh), feed, signature and relaunch with two notarised builds on an isolated install before touching public distribution. |
| **One stranger's account** | Check the gated training default, private pod boot kit and prompt writer downloads with an unrelated account. Train, render and recover the result. Make each default path work with that user's own access. Explain any remaining advanced prerequisites before rental. |
| **Read What I Wrote** | KRA-1548 · F06 adds one bundled [`ltx-shot-prompt` skill](app/Sources/ShotsMedia/Resources/Skills/ltx-shot-prompt/SKILL.md) via [LTXPromptSkill](app/Sources/ShotsMedia/LTXPromptSkill.swift) shared by Blockout and Production with structured cast, keyframe, camera, sound, music and verbatim dialogue facts, and [LTXClip](app/Sources/ConceptStudio/Production/LTXClip.swift) freezes the exact reviewed LTX wording without node-35 or cast string assembly. Offline recorded-reply, paired-key two-person reopen/replay and malformed-reply checks pass (zero H3 tags, duplicated cast lines or implicit image uploads); live Prompt-model writing, live LTX render screening against the exact frozen passage, and L04/L08 sheet or multi-cut recipes remain owed. |
| **The Kitchen Has Its Own Queue** | [F03’s separate LTX text worker](app/docs/SERVERLESS-RENDER.md#ltx-text-worker--offline-acceptance) accepted a [121-frame Studio take](pod/scripts/tests/ltx-text-take.json) twice with miniature weights and simulated Comfy output. All 32 audio lengths are covered offline. A failed media check keeps the take and warns in the receipt. The 16 December text screening covers picture, audio streams and two job timings. First and last frames and adapters remain separate work. |
| **One credits reel** | KRA-1591 · F48 adds pre-delivery model and media provenance inspection and sanitized local JSON receipts in [SceneDeliveryProvenance.swift](app/Sources/ConceptStudio/Production/SceneDeliveryProvenance.swift), [SceneDeliveryProvenanceResolver.swift](app/Sources/ConceptStudio/Production/SceneDeliveryProvenanceResolver.swift), [SceneDeliveryProvenanceView.swift](app/Sources/ConceptStudio/Production/SceneDeliveryProvenanceView.swift), and [SceneExportSheet.swift](app/Sources/ConceptStudio/Production/SceneExportSheet.swift), consolidating active resolved cut placements, actual applied finishes (matching resolved cut source, trim, and digest), recorded engine/variant/revision pins without fabricating missing revisions, ancestor derivations (repairs, refinements, previous-shot keys, traceable F60 take excerpts, and original frame picture receipts), references/adapters, published model terms, and explicit unknown entries while excluding removed shots and keeping private paths, credentials, prompts, and Studio settings out of receipts and deliverables. Offline fixtures ([SceneDeliveryProvenanceTests.swift](app/Tests/ConceptStudioTests/SceneDeliveryProvenanceTests.swift)) verify pure LTX, mixed H3→LTX derivations, stale/disabled finishes, multi-variant H3 revisions, repair/refinement inputs, missing ancestors/unverifiable media, and redaction; live L24/X10 review in an exported production and owner legal review remain owed. Also open the installed app and find the licence for each thing it carries: the updater, the ONNX runtime, the YAML parser and the face model, and record sign-off on the [terms and privacy wording](app/docs/BETA-PLAN.md) before inviting testers. |
| **Same clock in the fitting room** | Two [blind fitting checks](https://github.com/RationallyPrime/concept-studio/actions/runs/49734857017) lost their simulated spending protection under load. The fake rental and both watchdog replies now use the same instant. The app still rejects a heartbeat older than 20 seconds. Check the live render pod watchdog separately. |
| **One green light that means it** | The [Shot Setup repair](https://github.com/RationallyPrime/concept-studio/pull/304) passed lint. In the [joined run](https://github.com/RationallyPrime/concept-studio/actions/runs/49701011460), Edit, demo mode and external open timed out while the rest of the suite was still advancing. CI runs playback and window transitions separately from media exports, then runs the remaining tests. In the combined local build, Follow exceeded the 30-second wait for a saved mask. Running it with the other window interactions took 0.9 seconds. Two suites that encode real H.264 failed when the hosted runner shared its encoder between parallel tests, so they run in that group too. The New set sheet missed a ten-second wait among the other window tests and moved there as well. Every test still runs in exactly one of the three groups. The assertions and watchdog are unchanged. Confirm this split on a hosted Mac. Verify interruption and recovery through the installed app. |
| **One honest programme note** | The [RefPack plan](app/docs/SERVERLESS-PLAN.md) now records current behaviour. Keep the [decision log](docs/ADR-LOG.md), status pages and README aligned with the release. Preserve superseded decisions as history. |

**What is already green** · [Matching worker digests](app/docs/SERVERLESS-RENDER.md#matching-workers-for-the-refpack-only-graph), [serverless stop and recovery](https://github.com/RationallyPrime/concept-studio/pull/261) and [RefPack receipt reuse](https://github.com/RationallyPrime/concept-studio/pull/272) are on main. Prove lost acknowledgements and cancellation races from the installed app without duplicate charges. A lost response can leave the bill unknown.

**Private screening** · A small invited group installs the signed build, uses its own accounts, makes a first take and reports where it got stuck. **Public premiere** · Repeat on a clean Mac with the public installer, cleared sample, working update feed, current credits, privacy choice, account requirements, measured costs and honest limits. A release gets its date when the director approves it.

[Crew business · Open proposal for the Weave review loop](https://github.com/RationallyPrime/concept-studio/pull/183)

## Keep the Take

*49 studies · 64 feature briefs · One spoon still going round and round.*

The **F** numbers identify the proposed changes. **KRA** numbers are the corresponding Linear tickets for the crew. Each row stands on its own here. **H**, **L** and **X** point to the comparisons below. The order respects the 23 ticket dependencies. A brief can still need footage, an adapter or a decision. The studies are questions. Only the screening notes record results.

### Production order

<details>
<summary><strong>A first LTX take and a comparison clock</strong> · 8 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F01 | KRA-1543 | Choose a model and see its actual shot requirements | H01, H03, L01, L24 | — |
| F06 | KRA-1548 | Give LTX its own context-aware prompt-writing skill | L02, L04, L08 | — |
| F33 | KRA-1576 | Review the rehearsal and rendered take on one clock | H07, H13, L03 | — |
| F02 | KRA-1544 | Run an LTX-only managed rental without H3 downloads | L01, L24 | — |
| F03 | KRA-1545 | Render an LTX clip on a dedicated serverless worker | L01, L24 | — |
| F04 | KRA-1546 | Submit, track, stop and recover LTX serverless takes in Studio | L24, X08 | F03 |
| F53 | KRA-1595 | Submit approved first and last frames on serverless LTX | L01, L02, L24 | F04 |
| F54 | KRA-1596 | Stage a verified LTX identity checkpoint on serverless | L06, L24 | F04 |

</details>

<details>
<summary><strong>Direct H3 with cast, boxes, edges, geometry, timed keys and references</strong> · 7 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F64 | KRA-1606 | Show which cast references the approved H3 prompt actually uses | H02, H04, H12 | — |
| F34 | KRA-1577 | Use existing layout boxes to steer H3 shots | H07 | — |
| F35 | KRA-1578 | Use rendered contours, geometry and drawn guides for H3 | H08, H09 | — |
| F36 | KRA-1579 | Anchor an interior movement or soundtrack at an exact H3 frame | H05, H06, X03 | — |
| F37 | KRA-1580 | Select edit, continuation or motion intent for a video in Cast & World | H04, X01 | — |
| F38 | KRA-1581 | Use an approved take as a structural H3 guide | H08, X02 | F35 |
| F42 | KRA-1585 | Preview cast and control coverage across long-take overlaps | H12, X03 | — |

</details>

<details>
<summary><strong>Light the rehearsal and keep the cast in LTX</strong> · 10 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F05 | KRA-1547 | Load verified LTX Hub adapters in Cast & World | L06, L04 | — |
| F07 | KRA-1549 | Approve a Cast & World reference sheet for a shot | L04 | — |
| F08 | KRA-1550 | Render with Ingredients from the approved sheet. [Advanced can now queue one quoted take](app/Sources/ConceptStudio/Production/LTXIngredientsSheet.swift) on a compatible managed pod. The matching worker and the L04 and L05 screenings remain. | L04, L05 | F07, F06 |
| F09 | KRA-1551 | Turn the clean rehearsal into a styled opening key | L03, L05 | — |
| F10 | KRA-1552 | Render LTX with layout and timed art direction | L03, L05 | — |
| F55 | KRA-1597 | Render a reviewed Ingredients sheet on the LTX endpoint | L04, L24 | F04, F08 |
| F56 | KRA-1598 | Carry a rehearsal and art keys into serverless Layout to Render | L03, L05, L24 | F04, F10 |
| F62 | KRA-1604 | Offer both staging and appearance control on a single LTX shot | L03, L04, L05 | F08, F10 |
| F11 | KRA-1553 | Derive sparse motion tracks from staged points | L09 | — |
| F12 | KRA-1554 | Render LTX with pose, depth or edge guides | L09 | — |

</details>

<details>
<summary><strong>Carry a performance across engines and change only one part</strong> · 14 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F60 | KRA-1602 | Reuse an approved take as motion, audio or a still in Cast & World | X10, H04, H05 | — |
| F17 | KRA-1559 | Isolate a moving foreground as reusable soft alpha | L11, X04 | — |
| F18 | KRA-1560 | Recover and save a moving clean plate | L12, X04, X10 | — |
| F19 | KRA-1561 | Recompose an approved performance over a replacement set | X04, X10 | F20 |
| F20 | KRA-1562 | Track and review a garment or repair mask through an interval | X05, X06, H11 | — |
| F39 | KRA-1582 | Repair an H3 region with a moving alpha mask | H11, X06 | F20 |
| F40 | KRA-1583 | Use Union source and mask for directed H3 replacement | H10, X04, X05, X06 | F20 |
| F41 | KRA-1584 | Offer ReFrame for a bounded repair | H11 | — |
| F21 | KRA-1564 | Repair a masked LTX clip with original sound | L10 | F20 |
| F45 | KRA-1588 | Show directors which parts of a take a revision will preserve | X07 | — |
| F61 | KRA-1603 | Carry a reviewed repair into the next approved directing action | X07 | F45 |
| F46 | KRA-1589 | Carry one recorded performance into a new role or outfit | X05, X06, X10 | F40, F37 |
| F50 | KRA-1593 | Keep the second actor separate during a face repair | H14, X05 | F39 |
| F49 | KRA-1592 | Preview a small viewpoint change before generating it | H14 | — |

</details>

<details>
<summary><strong>Judge speed by a take worth keeping</strong> · 6 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F57 | KRA-1599 | Show actual H3 speed preset fit alongside cast adapter warnings | H03, H15 | — |
| F43 | KRA-1586 | Keep acceleration off the H3 refinement pass independently | H15 | — |
| F15 | KRA-1557 | Offer the LTX fidelity decoder on an approved clip | L02 | — |
| F26 | KRA-1569 | Render a cheap draft and promote it through Pixel 2×. [Advanced now offers both](app/Sources/ConceptStudio/Production/LTXPixelSheet.swift) on a managed pod. The matching worker and the L17 cost and picture comparison remain. | L17 | — |
| F27 | KRA-1570 | Finish a decoded take with tiled detail refinement | L18 | — |
| F47 | KRA-1590 | Review actual production costs across drafts, repairs and final takes | X08 | — |

</details>

<details>
<summary><strong>Direct sound, cuts, motion, framing, weather and light</strong> · 7 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F13 | KRA-1555 | Drive a performance from an approved recording | L07, H05 | — |
| F14 | KRA-1556 | Generate connected cuts and retain their edit marks | L08 | F06 |
| F16 | KRA-1558 | Choose simulated capture speed while keeping playback fixed | L13 | — |
| F22 | KRA-1565 | Extend a shot canvas for a different aspect ratio | L10 | — |
| F23 | KRA-1566 | Relight an approved interval for night | L14 | — |
| F24 | KRA-1567 | Add rain or water to a selected interval | L15 | — |
| F25 | KRA-1568 | Make a loop from a still with selective motion | L16 | — |

</details>

<details>
<summary><strong>Master, restore and check provenance</strong> · 7 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F52 | KRA-1563 | Produce an HDR master and a separate SDR review proxy | L19 | — |
| F28 | KRA-1571 | Preserve EXR and HLG through HDR delivery | L19 | F52 |
| F29 | KRA-1572 | Restore focus on a selected take | L20 | — |
| F30 | KRA-1573 | Remove compression damage on import | L21 | — |
| F31 | KRA-1574 | Restore damaged archive footage with an original comparison | L22 | — |
| F32 | KRA-1575 | Colourise a monochrome clip as a new take | L23 | — |
| F48 | KRA-1591 | Check model and media provenance before a delivery | L24, X10 | — |

</details>

<details>
<summary><strong>Train and test on genuinely unseen material</strong> · 5 briefs</summary>

| Brief | Ticket | A director can… | Studies | Needs |
| --- | --- | --- | --- | --- |
| F44 | KRA-1587 | Compare held-out identity clips for an LTX training run | L06 | — |
| F58 | KRA-1600 | Train a Ref2VA adapter for transferring one prop to a character | X09 | — |
| F51 | KRA-1594 | Test a fitted adapter on unseen paired examples — end-to-end blind fitting exam wired in [FittingExam.swift](app/Sources/ConceptStudio/GPU/FittingExam.swift), [FittingExamTally.swift](app/Sources/ConceptStudio/GPU/FittingExamTally.swift), [FittingExamRender.swift](app/Sources/ConceptStudio/GPU/FittingExamRender.swift), [FittingExamModel.swift](app/Sources/ConceptStudio/GPU/FittingExamModel.swift), [FittingExamView.swift](app/Sources/ConceptStudio/GPU/FittingExamView.swift), and [FittingTrainingView.swift](app/Sources/ConceptStudio/GPU/FittingTrainingView.swift), reusing `#316` verified checkpoint/evidence checks and `FittingTrainingProvenance` in [FittingDataset.swift](app/Sources/ConceptStudio/GPU/FittingDataset.swift). Starts from an empty exam sheet, locks exam role to the real `FittingDataset` (`outfit`/`item`), requires verified training evidence and seen identity/outfit guards beyond image hashes before marking anything held-out, builds matched off/on `H3CockpitGraph` Ref2VA requests (`referenceCheckpoint`, `picture_1`/`picture_2`, node `155` LoRA off vs on, target excluded), quotes and dispatches matched pairs in randomized blind presentation order through the existing managed H3 ComfyUI pod (`ComputeJobRequest.fittingExamPair`, zero Hub upload; warm training-pod `generate_results.py` lacks paired `ctrl_img` support and Serverless requires a published Hub LoRA), persists `clientID` before `POST /prompt` to reconcile lost replies without double-spending, retains uncertain/collecting states on interruptions and resumes unsubmitted halves after recovery, refuses scoring before media exists, allows partial blind assessment without exposing order, marks byte-identical pair outputs inconclusive, invalidates both pair choices and separate blind criteria after output replacement, and preserves `fitting_exam.py` ASCII-escaped digest/tally parity. Offline Swift tests ([FittingExamTests.swift](app/Tests/ConceptStudioTests/FittingExamTests.swift), [FittingExamRecoveryTests.swift](app/Tests/ConceptStudioTests/FittingExamRecoveryTests.swift)) and `pytest` (`test_fitting_exam.py`, `test_h3_recipe.py`) pass; live X09 consented held-out renders and blind human judging remain owed. | X09 | — |
| F59 | KRA-1601 | Prepare and train an LTX control adapter from paired videos | X09, L09 | — |
| F63 | KRA-1605 | Review synchronized LTX training pairs in Studio | X09, L09 | F59 |

</details>

### Experiments that may or may not end in tears

Use the same source, direction and seeds within a comparison. Watch motion and listen before revealing time or cost. Separate cached work from a fresh pass. Count failures and retries in the price of the chosen take.

**L02 · A knock at the door.** *Private screening log.* We asked for one knock when the cube stopped. It stopped around 1.1 s. Three knocks started around 2.6 s. Changing only the refinement schedule preserved the mistake. The 48.94 s run sampled both stages and the 39.83 s run reused the draft and enlargement. Both refinement samplers took about 15.2 s. No speed win established.

<details>
<summary><strong>H3 · endpoints, cast, control and repair</strong> · 15 studies</summary>

| ID | Study | Comparison |
| --- | --- | --- |
| H01 | FL2VA endpoints | Text versus first, last and paired anchors. Separate opening fidelity, arrival and path freedom. |
| H02 | Ref2VA cast and wardrobe | Named roles, unmatched source wardrobe and reference crowding. Use stills, wardrobe and plates. |
| H03 | FL2VA versus Ref2VA | Match text and composition, test correct identity LoRA against none, compare joint speech, movement and identity. Keep training variants distinct. |
| H04 | Ref2VA video intent | Editing, reference generation and continuation from the same source. Measure appearance leakage. |
| H05 | H3 voice and soundtrack | Separate voice timbre, soundtrack reuse, AddGuide audio placement and mux. Evaluate Icelandic line and delivery across a cut. |
| H06 | FL2VA contact guides | Endpoint keys alone versus localized AddGuide image, clip and clip with audio. |
| H07 | Kitchen pose and layout | Direct rehearsal pose versus VACE boxes versus no control. Replicate Kitchen with Ref2VA, also matched FL2VA. |
| H08 | Prop and set controls | Union Canny, HED, MLSD, depth, scribble and Gray in isolated comparisons. Track cup and architecture. |
| H09 | Control timing and interaction | Strength, timing and structural control with RefPacks and Licon v2 at 1.0. Test a second control only if supported. |
| H10 | Union background inpainting | Recheck historical black set using v2 with known mask. Pair manual source with/without structural guide, neutral fill verification, full vs Turbo 4. |
| H11 | Moving region repair | Compare existing Forge span and region with moving spatial masks and ReFrame. Test band and copy-back. |
| H12 | Long take handoff | One beat per window, matched transfer in/out of overlap, global cast IDs, control alignment, reference tokens and Licon. |
| H13 | Kitchen grid artefacts | Reproduce the original 362-frame defect. Isolate guide, attention and decode using frozen upstream inputs. |
| H14 | Identity and viewpoint | Single lead + secondary face pass, Viggle vs repair, CrossView small orbit vs re-render. Detect swaps. |
| H15 | H3 speed and refine | Full vs PDMD4, PDD8 and Pika6 where compatible. Pika base plus unaccelerated partial denoise. Test each stage. |

</details>

<details>
<summary><strong>LTX · rehearsal, performance, finishing and delivery</strong> · 24 studies</summary>

| ID | Study | Comparison |
| --- | --- | --- |
| L01 | LTX rental and precision | Known first/last take via isolated then normal managed route. BF16 reference vs INT8 vs Blackwell NVFP4 with matching inputs. |
| L02 | LTX image endpoints and fidelity | Text, first, paired keyframes, single vs two stage, DFR vs standard. Account for extra decoder. |
| L03 | Layout to Render | Kitchen clean rehearsal, styled opening, optional midpoint/end, choreography against direct and SolarRenderer. |
| L04 | Ingredients | Lanternfall. Panel size, portrait and turnaround, wardrobe, prop and location retention against no sheet. Include 2.3 control. |
| L05 | Layout and Ingredients | Two conditioning strategies versus single adapters, including staged art-directed keys. No unsupported stack claims. |
| L06 | LTX identity training | Matched authorised identity ladder against held-out images, no adapter, no trigger and current H3 trained identity. |
| L07 | Audio to video | Icelandic dialogue, exact original audio and lip sync vs generated speech, optional first frame. |
| L08 | Multishot continuity | Connected shots vs independently keyed generation, dialogue across cuts, identity and voice. Distinguish continuous takes. |
| L09 | Sparse tracks and Union | Derive motion tracks, pose, edge and depth from staging. Explicit 2.3 weights on 2.5 where required. |
| L10 | Inpaint and outpaint | Hand fix and portrait to widescreen. Measure retained area and original sound. |
| L11 | Alpha Gen | Hair, glass and motion blur, moving edges plus chunked >145 frames and padding. |
| L12 | Clean Plate | Edge vs central occluder, camera movement, empty plates and tracking. |
| L13 | Slow Motion Control | Capture speed 1 through 0.025 at fixed playback against post RIFE. |
| L14 | Day to Night | Matched take relighting, guidance sweep with day geometry, vertical drift. |
| L15 | Water Simulation | Rain, spray, moving fabric and wet reflections. Identity, strength and time-local onset. |
| L16 | Cinemagraph | Book cover loop. Isolate subject drift, typography and seam. |
| L17 | Pixel Spatial Upscaler | Low-resolution draft then 2x vs direct. Evaluate cost per approved result. |
| L18 | Refine Details and finishing | Same source resize, SeedVR2, H3 latent where valid, detail pass, spatial 2x and combination. 4K and optional 8K tiling. |
| L19 | HDR | SDR to EXR and HLG plus native HDR round trip, calibrated highlights and clipping. |
| L20 | Deblur | Focus blur vs motion smear vs intact face. |
| L21 | Decompression | Known clean master degraded at matched bitrates. Texture vs invention. |
| L22 | Restore | Controlled archive damage and authentic archive sample. Fidelity and flicker. |
| L23 | Colorization | Held-out colour truth and monochrome continuity. |
| L24 | LTX-only first film | Cold and warm serverless path vs pod, provisioning, cancellation, offline preflight, no H3 weights. Mixed edit separately. |

</details>

<details>
<summary><strong>Across engines · what survives the change</strong> · 10 studies</summary>

| ID | Study | Comparison |
| --- | --- | --- |
| X01 | LTX to H3 video | 209 frames. Approved LTX direct, same LTX as edit, timing reference and H3 baseline. Separate performance and likeness. |
| X02 | LTX to H3 structure | Extract pose, depth, layout, edges, alpha from same LTX video. Compare RGB, derived-only, joint and direct rehearsal. |
| X03 | LTX insert in long H3 take | Short movement clip and interior keys against full reference, across a seam. |
| X04 | Keep foreground | Original RGB, Clean Plate, conventional composite, hard Union and soft paste. Motion edges, reflections and audio. |
| X05 | Replace performer | Same plate, new actor. Tracked foreground vs reference editing vs face-only. Include partial occlusion. |
| X06 | Change only the garment | Tracked garment mask, preserved hands and face. Compare H3 methods, one continuous outfit transition, check pattern. |
| X07 | Directed revisions | Natural language selection of preservation constraints, compound request, estimated vs actual changes and user review. |
| X08 | Cross-model cost per accepted take | Same brief, include failure, retries, transfer and post. Compare measured total with preference including blind audio. |
| X09 | Specialised adapter training | Paired Ref2VA transfer proof, held-out builds and wardrobe, compare to identity stand-in. Separate future LTX IC training feasibility. |
| X10 | Carry production assets forward | Extract matte, performance, stills, plate, audio and reusable asset roles. Reopen, link to new take, avoid duplicate publication. |

</details>

**Late submissions** · Try Meridian against the H14 viewpoint baseline. Watch for a second actor appearing where one was enough. Compare Steppe to the usual latent enlargement, Veda to Sol with matched early dense attention, and motion and realism adapters to the unmodified take. Keep these candidates outside the count until they earn a study.

## Award winners

*The bit where we thank the people who made the shot possible and show the take that went wrong.*

| Print | What made it through | What the audience still gets to question |
| --- | --- | --- |
| [First screening](app/docs/APP-STATUS.md#training-and-filmmaking-on-main) | RefPack stills to video, a protected training checkpoint and a mixed-model edit all made it through their respective checks. | A recovered checkpoint can still be a dreadful tailor. A changed pixel tells us nothing about likeness. |
| [Second Call](https://github.com/RationallyPrime/concept-studio/compare/2b855e18...ecc37454) · private 0.9 | Nineteen PRs. Film setup, [prompt routing](https://github.com/RationallyPrime/concept-studio/pull/263), [shared H3 timing](https://github.com/RationallyPrime/concept-studio/pull/270), [current-format saves](https://github.com/RationallyPrime/concept-studio/pull/271), [RefPack-only rendering](https://github.com/RationallyPrime/concept-studio/pull/265) and pinned workers. Our private screening log records synthetic movies from both H3 routes. | An expired queue attempt is part of the story. Show a real first account going all the way through. Track serverless spend and keep dedicated rental limits enforced. |
| [The three test cuts](https://github.com/RationallyPrime/concept-studio/compare/ecc37454...90952312) · after 0.9 | [Editor](https://github.com/RationallyPrime/concept-studio/pull/276), [core](https://github.com/RationallyPrime/concept-studio/pull/277) and [workers](https://github.com/RationallyPrime/concept-studio/pull/278). Fifty test files, 2,615 fewer lines. | No production behaviour changed. Keep evidence for billing, recovery, camera and editing guarantees. |

## Submit a film

Give it a title. Write the line a director would actually say. Tell us what happens today, then name the shot that would convince a sceptic. Link the existing plan or pull request if there is one. A short gets one row. Promote it when it earns the screen time.

Once the shot works, replace the pitch with a link to the result and the build that did it. Leave the embarrassing first take in the breakdown.

*The festival closes when we run out of impossible shots. We have booked the hall indefinitely.*
