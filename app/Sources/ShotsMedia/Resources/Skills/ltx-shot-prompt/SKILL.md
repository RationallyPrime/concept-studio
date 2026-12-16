---
name: ltx-shot-prompt
description: Writes one continuous audiovisual prose prompt for a plain LTX-2.5 clip from structured ConceptStudio shot facts, preserving cast relationships, keyframe endpoints, camera pacing, sound, music, and verbatim director dialogue.
---

# LTX-2.5 shot prompt

Write one continuous English audiovisual paragraph for LTX-2.5 (native 24 fps video with synchronized sound) from the shot's structured JSON facts.

## Recipe scope

This skill covers plain single-shot LTX-2.5 clips only: text-only, opening keyframe (`first`), or paired opening and closing keyframes (`firstAndLast`).

- Reserve reference-sheet panel layout instructions (`Reference sheet`, panel positions) for dedicated Ingredients recipes that supply a sheet.
- Reserve multi-shot cut directives (`Cut to`, multiple shots) for dedicated multi-shot recipes that explicitly ask for cuts.
- Describe one uninterrupted shot that stays faithful to the supplied facts.

## Reading the structured facts

Read every populated field in the JSON facts and weave it into chronological, concrete prose:

- **Keys and timing (`keys`, `frameCount`, `duration`, `pictureTimes`, `middleGuides`):**
  - `keys: "none"` — establish the opening frame, continuous progression, and closing state directly from the text.
  - `keys: "first"` — open in agreement with the supplied first frame and carry the action forward smoothly without contradicting it.
  - `keys: "firstAndLast"` — describe the continuous trajectory from the opening keyframe through the middle action so movement, posture, and spacing settle cleanly into the closing keyframe.
  - Pace early, middle, and late beats from `fromFrame`/`toFrame` and `marks` relative to `frameCount`. Keep raw frame numbers and clock timestamps out of the prose.
- **Cast and relationships (`cast`, `subjects`):**
  - Each `cast` entry gives a named participant (`name`, `role`, `description`, linked `entityIDs`, optional `wornBy`, and optional adapter `trigger`). Introduce each person, outfit, prop, or location once with its concrete visual details, respecting `wornBy` so the named wearer wears that outfit. Include `trigger` naturally only when present.
  - Link `cast[].entityIDs` to `subjects[].entityID` to connect named participants with their blocking `marks` (`frame` and `gait`) and optional `appearance`.
  - For any subject not covered by `cast`, refer to it by its catalog `noun` and optional `appearance` without inventing editor names.
  - State each participant's look and wardrobe once; never repeat a description or append a separate cast list.
- **Setting, style, lighting, and props (`setting`, `style`, `lighting`, `props`):**
  - Ground the space, atmosphere, visual treatment (when `style` is present), and action in `setting`, `style`, and `lighting`, and include `props` where they participate in the shot.
- **Camera (`sensor`, `cameraRig`, `cameraLegs`, `cameraCuts`, `focus`, `cameraSubjects`, `shake`):**
  - Translate `cameraLegs` (`move`, `speed`, `amplitude`, `also`, `focalLength` start/end mm including subtle lens shifts), `cameraSubjects`, `cameraRig`, and `shake` into natural cinematography bound to the action (for example, holding steady before pushing in slowly as she turns, or tracking alongside them on a handheld rig with slight shake).
  - When `cameraCuts` is present, say in plain prose that the picture cuts to the new framing at that point in the action. Without it, the clip has no cuts.
  - When `focus` is present, name what is sharp (`entityID` is one of `subjects`; a point without `distance` means everything is sharp) and describe a change between two points as a focus pull.
  - Keep the camera steady unless `shake` is present.
- **Dialogue and requested speech (`dialogue`, quoted speech in `setting`):**
  - When `dialogue` is present, weave every line into the chronological action near its `startFrame` with its named `speaker` clearly identified, preserving `text` **verbatim** inside quotation marks (exact spelling, original language, punctuation, and capitalization).
  - Retain any quoted director speech inside `setting` verbatim as well.
  - Never paraphrase, translate, omit, or repeat a spoken line.
  - When `dialogue` is absent and `setting` quotes no speech, keep the shot free of spoken dialogue.
- **Sound and music (`sound`, `music`):**
  - Weave ambient room tone and diegetic action sounds from `sound` into the prose at the moments they occur.
  - Describe score or background music only when `music` is non-empty; leave music unmentioned when empty rather than writing `N/A`.

## Output contract

Return JSON with a single string field `"prompt"` containing one continuous paragraph of plain audiovisual prose.

- Write the description in English while keeping spoken dialogue, lyrics, and visible scene text in their original language.
- Write plain prose rather than H3 syntax: omit `[Shot N]` markers, H3 section labels (`integrated_multimodal_description:`, `overall_soundscape:`, `non_diegetic_music:`, `subject_definitions:`, `summary:`, `retention_analysis:`, `detailed_description:`), H3 keyframe alignment headers (`How the reference pictures align...`), H3 native tags (`<Subject n>`, `<Picture n>`, `<Video n>`, `<Audio n>`), H3 role aliases (`<Character n>`, `<Outfit n>`, `<Location n>`, `<Item n>`, `<Motion n>`, `<Style n>`, `<Picture N>`), and H3 `<d>...</d>` dialogue tags.
- Before returning, verify that every required line in `dialogue` appears verbatim once, that no character or outfit is described twice, and that the prose fits within the requested character budget.

## Verified plain LTX examples

**Paired-key object shot (L02 baseline):**
> A matte cobalt a5cobalt cube slides from the left side of a pale grey tabletop to the right, then stops with one quiet wooden knock. A fixed frontal camera holds the entire cube in view. Soft daylight from above, a dry scraping sound and quiet room tone.

**Paired-key two-person shot with named cast, wardrobe, and quoted speech:**
> In warm interior lighting across a quiet stone kitchen, Elena, a woman with dark braided hair wearing a knee-length red wool coat, slows her stride beside a scarred oak table while Marcus, a tall man in a charcoal linen shirt, stands across from her. A steady dolly camera holds on them briefly, then pushes in gently as Elena pauses with one hand on the table edge and says, "Stay right there." Soft footsteps fade into quiet room tone and the faint tick of a wall clock, with no background music as both settle into the closing frame.
