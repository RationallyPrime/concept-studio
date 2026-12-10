---
name: h3-prompt-writing
description: "Write MiniMax H3 video generation prompts for T2VA, I2VA, FL2VA, L2VA, and Ref2VA, including H3Forge weighted prompt timelines and shared image, video, and audio references. Use when rewriting multimodal requests into H3 prompt structures, composing integrated_multimodal_description, overall_soundscape, and non_diegetic_music, aligning keyframes, defining reference labels, preparing independently encoded prompt beats with global_prompt, segment_durations, and a configured delimiter for H3Forge context windows, or choosing and prompting the five techniques: long take, relay, clips, resample, and inpaint."
---

# H3 Prompt Writing

## Compatibility

Portable to any agent that can read local files. Prompt writing requires no API calls or running model. The `agents/openai.yaml` file adds optional ChatGPT/Codex UI metadata. Timeline separators and duration settings belong to H3Forge Pipe Timeline / Reference Pipe nodes; native MiniMax Hub/API prompts do not interpret them. Preserve valid native special tokens such as `<|cutoff|>`.

## Workflow

1. Identify the input mode: T2VA, I2VA, FL2VA, L2VA, or full-reference Ref2VA.
2. Name the technique: long take, windowed multi-shot generation, relay, clips, resample, or inpaint (see Techniques). Then identify the destination and supplied graph. Use one native prompt by default. For `H3 Forge — Pipe Timeline Prompt` or `H3 Forge — Reference Pipe Timeline Prompt` with `H3 Forge — Timeline Context Windows` or `H3 Forge — Chained A/V Context Windows`, read `references/pipe-timeline-en.txt`, including for a one-segment reference workflow.
3. Choose prompt beats from the intended action, then match them to the windows. H3 is trained on 4–15 s outputs (MiniMax H3 system card), so one context window longer than 15 s is out of distribution. A shot longer than 15 s always gets several windows of at most 15 s, one beat per window, even when it is one continuous action: split the action into beats. Every beat's text starts with the same opening block, identical down to the token (style, setting, every person on screen throughout in full; no positions, actions or camera), followed by that beat's own action; the overlap, hand-off and shared-opening machinery exists to make those windows agree. Several beats on a windowed take need exactly one beat per window: under `blend` each window carries the beat it mostly covers, so with more or fewer beats than windows a window reads the wrong beat, lines are lost and the story replays. Take the window count from the workflow's plan (the timeline context node's planner or the cockpit's validate pass); done when the beat count equals it. On a clip of at most 15 s that fits one window, any number of beats works, each owned outright.
4. For base text/keyframe modes, read `references/base-en.txt`. For full-reference mode, read `references/ref-en.txt`. Preserve the selected guide's field names, section order, labels, and native dialogue syntax.
5. For plain I2VA, FL2VA, and L2VA keyframe-node workflows, keep one native prompt and align it with the actual supplied anchors. If the supplied Forge graph uses native `MiniMaxH3AddGuide`, preserve whole-clip anchor positions; a new prompt beat does not reset a keyframe to frame zero. A windowed keyframe or reference graph keeps the prompt node's own latent and connects it to the timeline context node's `latent` input; the seam setting does not touch keyframes or references.
6. For multiple Forge beats, supply one complete H3 structure per composed encoding. Use `global_prompt` for shared identity, environment, and voice anchors, and `segment_durations` for relative timing. Return these node settings separately from the prompt prose.

## Techniques

Name the technique before writing. **Long take**, **relay** and **clips** make video. **Resample** and **inpaint** repair a take worth keeping. One render can use several. A request for a continuous long scene is not met by separate short generations, nor by one execution containing deliberate shots. When a take fails, fix the prompt where the beats disagree; don't re-roll seeds as the routine fix.

- **Long take** (one sampler execution, longer than 15 s): H3Forge timeline context windows over one A/V latent under `segment_seams=blend`, with one beat per window and every window at most 15 s (Workflow step 3), each beat opening with the same token-exact block (`global_prompt` on a Forge timeline, one pasted opening string in the MMH3 cockpit). Never one unwindowed pass and never one prompt joined across the windows. Read `references/pipe-timeline-en.txt` §6a. Each window is evaluated with its assigned beat's complete text, its slice of the one evolving latent, the full audio timeline and global positions. Forge parses no prose timestamps, so text written as a beginning (an entrance, an establishing move) can be enacted again in a later window. Prepare each hand-off so the outgoing beat starts a movement the incoming beat continues, pin each subject's place in frame terms with the same words on both sides, and let nothing appear or vanish across it. Motion may cross a window boundary; dialogue should not (see Dialogue and Wording Traps). A long take holds the world better than the words, so a dialogue-dense scene goes to relay or clips.
- **Windowed multi-shot generation**: several deliberate shots in one execution with `segment_seams=exclusive`, where each beat owns its interval. It is not a long take, and exclusive ownership does not guarantee an exact decoded cut.
- **Relay**: the decoded last frame of one generation becomes the first frame of the next (`MiniMaxH3ImageToVideo` with `first_frame`), one execution per link. Write each link as I2VA from that image's actual ending state (`references/base-en.txt` §2.1), keep identity, wardrobe, light, layout and camera direction, and continue the visible action without a new beginning. Open every link on the framing the previous link ended on: a link whose prompt opens on another camera reproduces the anchor and then cuts. For a new angle at the join, either hold the anchor's framing for a beat and cut inside the link (the hold can be trimmed in the edit), or start the link from a designed key of the new angle instead of the decoded frame; chain decoded frames only for continuous action. The hand-off carries an image only, not motion or audio, so keep dialogue inside a link. A pipe delimiter in a relay script does not make it a long take.
- **Clips** (5–15 s): one complete native prompt per generation, with `[Shot N]` cuts where the story needs them, joined in the edit. Shared references support consistency but do not create temporal continuity.
- **Resample** (repair a time span): re-denoise an existing span, usually around a seam or flicker, at scheduler denoise below 1, keeping everything outside it. Choose a crop with context on both sides, aligned to the frame grid. Write one complete prompt describing the existing scene and the movement that connects both sides. No denoise value is universal: pick it for the defect and inspect the joins.
- **Inpaint** (repair a region): mask the existing latent so that only chosen regions and/or one A/V track are free. Mask strength limits each region, and that is separate from scheduler denoise; a dubbing pass can run at denoise 1.0 with a video-mask strength of 0.8. Write the full scene as it should play, including the change (a replacement line goes in `<d>`), and describe the retained context accurately. The mask, not the prose, limits what changes.

## Base Modes

- T2VA: build the full audiovisual timeline from text.
- I2VA: start from the first frame and develop forward from it.
- FL2VA: describe the continuous path between the first and last frames.
- L2VA: infer a plausible opening and converge to the supplied last frame.

Use `integrated_multimodal_description`, `overall_soundscape`, and `non_diegetic_music` in the order shown in `references/base-en.txt`.

On an H3Forge timeline, each segment plus its optional `global_prompt` prefix forms a complete T2VA prompt in that order. See `references/pipe-timeline-en.txt`.

## Full-Reference Mode

Ref2VA rewrites use `subject_definitions`, `summary`, `retention_analysis`, `detailed_description`, `overall_soundscape`, and `non_diegetic_music` in that order. Reference labels stay consistent across all sections.

In `summary`, after the square-bracketed task-type prefix, state the main action's progression and its end state in one or two sentences. Do not write the plot premise.

Read `references/ref-en.txt` for label rules, retention analysis, and complete examples.

On an H3Forge reference timeline, each composed encoding uses that full six-section rewrite with stable labels and the same actual reference assets. Shared sections may come from `global_prompt` when the final section order remains correct. See `references/pipe-timeline-en.txt` section 8 for sockets, VAE requirements, and the extent of render validation.

## Shot Craft

The reference guides set the format. This section covers what goes inside each `[Shot N]`, in every mode, beat and segment.

- **Action as a chain, not a label.** Expand each key action into preparation, trigger, acceleration, contact, reaction, recovery and final state. Use verbs with visible mechanics, such as shift weight, brace, draw back, lunge, swing through, recoil, stagger, recover and settle. Give each shot one main action chain. Do not pack several simultaneous actions into one shot.
- **Camera bound to the action.** Beyond motion type, amplitude and speed (`references/base-en.txt` §4.3), say what the camera follows and how it holds the subject: "tracks alongside her, keeping her in profile at her running pace", or "pushes in toward the instant of impact". Plain motion verbs such as orbit, whip-pan and handheld are fine where §4.3 has no term. Never write "dynamic camera".
- **Effects with cause and effect.** For fire, smoke, dust, sparks, debris, magic or lightning, state the trigger, the form, the direction and path of travel, and the effect on subjects and surroundings: nearby surfaces catch the light, the pressure pushes cloth and hair, debris carries the momentum of the impact.
- **Physical feedback.** Hair and clothing react to wind and force, dust lifts from footsteps and wingbeats, weapons recoil, and surfaces catch light from flashes. Use motion blur only for genuinely fast motion.
- **Light and material as observables.** Name the light source and its direction, any change in exposure or contrast, reflections, haze or volumetric light, depth of field and focus shifts, and how skin, leather, metal and stone respond.
- **Emotion as acting.** Replace words like "nervous" or "angry" with gaze direction, eyebrow and lip tension, jaw, breathing, shoulders and posture, grip, and what the character looks at.
- **Background motion stays alive.** If distant or background figures must keep moving, say that they keep walking or marching at a steady pace throughout the shot.
- **Continuity across shots.** Keep screen direction unless a reversal is intended. Track who holds what, the positions of weapons and props, and any damage, dirt, smoke or broken objects from shot to shot. Keep each sound in sync with the visible event that makes it.

## Output Rules

- Write rewrite sections in English; preserve dialogue, lyrics, and visible scene text in their original language.
- Describe each shot by composition, subjects, environment, actions, camera, sound, and the exact point where referenced content appears.
- Keep action density and dialogue length suitable for the intended beat. Forge schedules `segment_durations`; it does not parse or shift prose timestamps, and spoken onset is not exact.
- Do not add decorative pipes or Forge segment separators to native Hub/API prompts. For Forge, use the configured delimiter (default `|`) and escape a literal occurrence with a backslash; native `<|name|>` tokens are protected from splitting.
- For an MMH3 cockpit clip box, write only that clip's text. The cockpit opens the description with its trigger words and `style` field, and adds the shared soundscape and music unless the box carries its own `overall_soundscape:` or `non_diegetic_music:` line. A native instruction line, such as the I2VA alignment line, therefore cannot open the prompt. In relay mode every clip after the first starts from the previous clip's last frame, so begin `[Shot 1]` by describing that frame's state.
- Open with an explicit style tag that names the medium, such as `Photorealistic live-action, cinematic` or `3D CG animation`: right after `[Shot 1]` in base modes, and in the style sentence before `[Shot 1]` in Ref2VA. In an MMH3 cockpit box, the `style` field supplies it when filled; otherwise the box text opens with it. Quality adjectives such as "epic", "stunning" and "high quality" stay out.
- Keep each encoding under about 5,000 characters: the whole native prompt; on a Forge timeline, each segment together with its `global_prompt`; in the MMH3 cockpit, each beat's text together with the generated reference sections. If a prompt runs over, cut adjectives and repeated description first, then tighten the subject definitions. Never cut the shot timeline or dialogue.
- Do not add an `id="..."` header line or a `newly_generated` retention marker, and do not write dialogue as `speaks: "..."`. These come from third-party Singularity guides and are not part of the encoder format.

## Dialogue and Wording Traps

- Keep each utterance inside one beat, clip or relay link, and away from window overlaps: lines at an overlap get lost or repeated, and lines in a long take can drift up to a window early.
- Give each beat of a windowed take one speaker; two speakers' lines in one beat interleave.
- Name only the characters on screen in that beat. Naming an absent character calls her back, through her adapter when one is loaded.
- Sound or rhythm words near a `<d>` line get voiced: describe the visual ("two short flashes and one long flash") and keep the word out. Ellipses inside a line invite ad-libs.
- A voiceover `<d>` line over a close-up face still moves the lips despite the closed-lips wording; leave it out of the render and lay it in at assembly.
- Lens jargon and pseudo-tags such as `[FF_ANCHOR | t=0.0s]` are not read; use the camera vocabulary in `references/base-en.txt` §4.3.
- `[Shot N] At MM:SS.mmm` cuts land early, by up to about a second late in a 15 s clip; keep lines and key actions clear of a planned cut.

## Tips for Better Results

- Use unequal duration weights for unequal beats. Empty `segment_durations` means equal relative spans; longer prose does not buy more time. Forge reports the actual decoded-frame boundaries after snapping to H3's native grid.
- Keep reference labels consistent (e.g. `<Picture 1>`, `<Video 1>`, `<Audio 1>`) across every section — and, on a pipe timeline, across every segment.
- Prefer concrete visual and audio details over abstract words like "cinematic" or "beautiful".
- When using keyframes, clearly state how each supplied first/last frame or guide connects to the whole clip. A textual reference label does not create an anchor.
- Make every composed segment self-contained using `global_prompt` or explicit local descriptions. Avoid relying on another segment's text. Shared anchors and references support continuity; they do not guarantee identity or voice fidelity.
- A delimiter changes prompt ownership and is a different boundary from a window overlap; every window receives the full shared audio timeline either way.
- A beat boundary is soft by default: the context node's `segment_seams=blend` ramps one prompt into the next over about one window overlap, so write compatible ending and starting states. A hard change needs `segment_seams=exclusive` in the workflow, which is a node setting to report separately, not prompt text. A beat too short for any window, or any beat on a clip that fits one window, is always owned outright.
