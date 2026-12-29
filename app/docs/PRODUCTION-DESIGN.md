# Design brief: ConceptStudio as a production platform

> **Design record, 5–9 December 2026.** The sidebar, four shot steps, dark take review and scene viewer are still the film workspace. [ADR-0009](../../docs/ADR-LOG.md) sent ordinary rendering to serverless and kept pods for adapter training. **Render…** now opens a review before a job starts. The [manual](manual/Manual.md) is the current path. The feature summary’s “one rented GPU at a time” is the design as written that week.

The owner confirmed the original production brief on 2026-12-05. The four-step shot shell below records
the redesign of 2026-12-09. The original canvas decisions are preserved at the end.

## 1. Feature summary
ConceptStudio grows from "train an adapter" into "make a scene": train adapters, prepare reference pictures,
plan and render shots, choose takes, cut them into a scene, all on one rented GPU at a time. A shot is what
one generation produces, a take is one attempt at a shot, and a scene is a sequence of shots. It is for one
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

## 4. Scope

The original canvas covers the production journey at 1240×820. The first shot redesign slice implements
the navigation shell around the existing shot plan, stage, render queue, take review and scene edit.

## 5. Layout strategy

- **Sidebar.** The project switcher, Production and Cast & World sit above the scene list. Opening a scene
  widens the sidebar. Its shots appear in scene order, followed by **New shot**, a divider and **Edit** with
  its timeline icon. The selected shot expands to **1 Setup**, **2 Cast & References**, **3 Staging** and
  **4 Takes**. Selecting another shot opens Setup and collapses the previous shot. A hollow dot means zero
  take records, a filled dot means at least one. The numbered badges identify destinations, including after a render.
- **Adapter training.** Outside the scene workspace, the **Train an adapter** menu still opens the adapter
  library or starts a new adapter. The launcher and Cast & World's linked training runs also lead to training.
  Within a shot, a bound adapter's **Open training run** leads directly to its journey. Settings stays at the bottom.
- **Shot title strip and footer.** The breadcrumb reads project › scene › shot › step. **Advanced** uses
  the app-wide Advanced user preference. The footer shows the shot, step, compute status and **Render**.
  Each press of **Render** queues one take from the saved plan with its random or fixed seed policy.
  A measured estimate adds the price of that take. All four steps use the same render action.

- **Production:** resume only. The newest result as a large print, a short "waiting on you" list, a thin strip of
  the scene so far. It does not repeat the Cast, Shots or Scene screens.
- **Cast & World:** people, outfits, items, places, styles. One page each: its adapter (link into the training
  journey), its reference pictures (cut on white, token cost, audit warnings with the fix), the shots that use it.
- **Shot steps.** Each step has two narrow side columns and a wider centre. The additional graph controls
  appear beside the settings they affect when Advanced is on.

  | Step | Left | Centre | Right |
  | --- | --- | --- | --- |
  | **Setup** | Production holds the shot name and advanced run notes. | Creative Direction holds **Style**, **Shot**, **Soundscape** and **Music** in both modes. The Shot editor marks cast names and adapter triggers. It follows the Blockout draft until the user edits it. **Use Blockout draft** restores that link. Advanced places the two audio editors side by side. | Generation shows five aspect buttons, megapixels, read-only resolution, duration in seconds, speed, steps, seed and the cost basis. New shots start in the film's shape, 9:16 until someone chooses another, at 0.50 MP. Durations over 15 seconds use the long-take recipe automatically. |
  | **Cast & References** | **In this shot** groups bound assets and adds available assets from Cast & World. | The selected asset's pictures appear as a large print and a thumbnail strip. Browsing a picture only changes the preview. Adapter names the run and checkpoint. Text dims the pictures. | **Use** selects one method per participant. **Reference pack** selects a picture, RefMod build or RefPack set. **Wears** assigns a bound outfit to a character, independently of either participant’s method. The submitted prompt identifies the wearer. |
  | **Staging** | Choose **Blockout** when the shot has blocking, **A picture**, or **None**. The first frame can also use **Last frame of the previous shot** from its chosen take. | Select the first or last frame. Each well previews the key sent to Render. The plus in an empty well imports a picture into the project. The blocking strip below plays and scrubs the shot, or reads **No blocking**. | **Follow the blocking** uses the existing control-video branch and is disabled for an empty stage. **Open Blockout** opens the stage. Advanced includes control-video and anchor settings. |
  | **Takes** | Newest first, with a thumbnail and number. A rendering row shows progress. The chosen take has a check. | The selected take’s live preview becomes its delivered movie. Stop acts on that take. A finished take plays by default, with its original available. Comparison, repair, choosing and adding to the scene remain here. | **Finishing** sets the chosen take’s finished size and motion. **This take** shows the selected take’s speed, frame size and seed. |

  Setup saves the selected aspect and megapixels in the production shot plan and writes a grid-aligned
  canvas for Blockout. If Blockout or a plate changes that canvas, Setup and Render use the current
  canvas ratio. Exact named ratios use the pod's sizing rule and custom ratios use explicit dimensions.

  Run identity comes from submission. Takes can finish the whole chosen take at its original size or
  twice its size, and at 24 or 48 fps. When both operations are selected, interpolation uses the
  delivered upscale. Edit finishes each trimmed placement independently. A placement without a finish of
  its own plays the finished take, trimmed to the same moments.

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
- **Shot.** Write an empty shot’s prompt on Setup. An unstaged shot can queue directly from written text. For a planned shot, Render is available from any step.
  Queued, preparing and rendering shots show the actual job state. Issues and recovery actions appear with
  their status, including Open Compute, Check job and Retry. In Takes, review or repair a delivered attempt,
  choose it, add it to the scene and open it in Edit.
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
- Shot steps use column headings, control labels, current values and status in place of explanation paragraphs.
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
