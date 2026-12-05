# Design brief: ConceptStudio as a production platform

Status: confirmed by the owner, 2026-12-05, with the decisions at the end. Screen mockups are on the owner's design canvas. Shaped with /impeccable shape; consulted Gemini 4
and gpt-6.2-astra. Proposal only: the owner decides.

## 1. Feature summary
ConceptStudio grows from "train an adapter" into "make a scene": train adapters, prepare reference pictures,
plan and render shots, choose takes, cut them into a scene, all on one rented GPU at a time. It is for one
creator at a MacBook on factory settings who pays by the hour and works across several evenings.

## 2. Primary user action
Per screen, one: resume work (Production), get a cast member ready (Cast & World), render takes or choose one
(Shot), choose or repair a take (Take review), cut and export (Scene). Across the app, the compute line in the
footer always says what is running and what it costs.

## 3. Design direction
- **Visual lane:** Instant Print, unchanged (owner's choice, 2026-10-15). Charcoal film-back frame, light grey
  work surface, media as prints with captions in the bottom margin, one accent (developing orange), pink only
  for needs attention, the trigger in Ubuntu Sans Bold on peach.
- **Color strategy:** Restrained. Orange is only for the primary action, the current selection and the chosen take.
- **Per-surface override (decided today):** Take review and the Scene viewer use the charcoal film-back as their
  surface, because footage is judged against a dark surround. Every other screen stays light.
- **Scene sentence:** one person at a MacBook in the evening, lamp on, watching their own footage arrive take by
  take and deciding which attempt makes the cut while a rented GPU bills by the hour.
- **Anchors:** Final Cut Pro's viewer and timeline (frame-accurate, dark surround); a photographer's contact
  sheet and grease pencil (the print and the chosen mark); Linear's quiet lists (Production's "waiting on you").

## 4. Scope (decided today)
High-fidelity window mockups at 1240×820, light and dark as above, on a shareable design canvas, clickable
between screens, plus the footer's compute states and the Shot page's states. Not Swift.

## 5. Layout strategy (decided today)
- **Sidebar, two groups.** "Make a scene": Production, Cast & World, Shots, Scene. "Train an adapter": the
  adapters in progress; opening one shows the nine steps with their current names, order and ⌘1–⌘9, scoped to
  that adapter. Adapters live in a library usable from any project. Settings at the bottom.
- **Title strip:** project switcher. **Footer:** screen context on the left, the compute line in the middle
  (always present), the screen's one primary action on the right.
- **Production:** resume only. The newest result as a large print, a short "waiting on you" list, a thin strip of
  the scene so far. It does not repeat the Cast, Shots or Scene screens.
- **Cast & World:** people, outfits, items, places, styles. One page each: its adapter (link into the training
  journey), its reference pictures (cut on white, token cost, audit warnings with the fix), the shots that use it.
- **Shot (combined, decided today):** keys and prompt in a short strip, the takes as large prints (chosen one
  marked in orange), and an inspector with who-and-where (Adapter / Reference / Text only per cast member), the
  recipe (Clip up to 15 s, Long take 15 to 60 s), about 7 visible settings plus Advanced, and the cost estimate.
- **Take review (full window, dark):** two takes side by side locked to shot time, frame counter, a scrub bar
  with a marked span, Choose, and Repair (span, region such as a face, or a line of dialogue) that makes a new
  linked take. Each take shows the exact recipe and seed it was made with.
- **Scene (dark viewer):** a viewer over a strip of shot placements in order. A shot without a chosen take holds
  its place as a storyboard card. Trims are non-destructive and applied before any paid finishing; frame
  interpolation never crosses a cut. Export a movie, each shot's finished clip, or an edit list.
- **Compute:** the one pod (or none), what it runs, a queue mixing training and render jobs, spend against the
  cap, idle stop, Stop now. The pod agent's report is the source of truth.
- **Launcher:** two equal doors: Train an adapter, Start a production.

## 6. Key states
- Footer compute line: no GPU; preparing (billing, not yet working); running a job; idle (pink dot, "stops in
  N min"); stopping (until RunPod confirms); stopped (spend kept, storage price shown); status unknown (when
  the agent was last heard from).
- Shot: empty (Plan shot) → planned (Render takes, with cost) → queued / preparing / rendering (actual agent
  state) → takes arrived (Review takes) → chosen (Add to scene / Next shot); failed (reason and spend, Retry);
  blocked (pink: missing adapter, reference picture with a backdrop, over the cap) with "Fix N issues".
- A new render never unchooses the chosen take. Replacing a take that is already trimmed in the scene asks first.
- Production on a new project: a short checklist instead of the resume view.

## 7. Interaction model
Keyboard first as today: ⌘1 to ⌘9 inside the training journey, ⌘↩ for each screen's primary action. Take
review: space plays both, ← → step one frame, I and O mark a span. Confirmations stay window alerts with the
safe default; quitting with a running pod offers Keep running with the price.

## 8. Content requirements
Synthetic demo media (the bundled NORA7 practice photos) stands in for footage. Copy for each screen's one-line
explanation (from the consultants, edited):
- Production: "Pick up where you left off."
- Shot: "Plan one generation, compare the takes it gives you, and choose the one the scene uses."
- Scene: "Put the chosen takes in order, trim them, and export the finished scene."

## 9. References for the build
layout.md, typeset.md, interaction-design.md, clarify.md; DESIGN.md and InstantPrint.swift for tokens.

## 10. Open questions at the first canvas (all three answered in the decisions below)
- GPU pods and Monitor in the training journey would draw on the shared Compute view; that reopens part of the
  nine-screen decision.
- "Cast & World" versus "Assets" as the name.
- Whether Scene allows more than one scene per project (the design shows one, with a switcher reserved).

## Owner decisions, 2026-12-05 (after the first canvas)

1. **Compute and the training journey.** The journey keeps its nine steps; its GPU pods and Monitor steps open Compute filtered to that training job. One place owns pod state.
2. **The asset section is called "Cast & World"** (owner named it "Cast & Culture" and invited a better name; the design session proposed "Cast & World" and the owner accepted it).
3. **Projects and scenes are separate.** The app is organised around reusable assets: a project holds the Cast & World, and a project has any number of scenes. Starting a scene means picking its project. (Replaces "one scene per project".)

Consequences in the canvas, proposed by the design session: the sidebar gets a project level (Production, Cast & World) and a scene level (the project's scenes; the open scene shows Shots and Edit); the scene-level screen formerly called "Scene" is labelled "Edit" so the sidebar doesn't read "Rooftop scene › Scene"; a New scene sheet picks the project, defaulting to the current one; Cast & World can bring an asset in from another project as a copy.
