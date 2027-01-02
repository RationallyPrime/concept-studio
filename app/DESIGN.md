# ConceptStudio interface

These are the interaction conventions for current source. See [Product](PRODUCT.md) for the
audience, [decisions](../docs/ADR-LOG.md) for constraints and the [manual](docs/manual/Manual.md)
for walkthroughs.

## Direction and Instant Print language

ConceptStudio uses the **Instant Print** visual language (owner's choice, 2026-10-15; tokens in
[`app/Sources/ConceptStudio/InstantPrint.swift`](Sources/ConceptStudio/InstantPrint.swift)). The
user's frames, takes and training photos are prints on a worktable; the app is the dark film-back
frame around them.

- **Charcoal film-back frame (`InstantPrint.frame`):** surrounds the app via the title strip
  (`38 pt`), sidebar, bottom compute/action footer (`64 pt`) and the opening screen's footer
  (`290 pt`). Always rendered in `.dark` appearance with light ink (`frameText` / `frameItem`) and
  muted secondary labels (`frameMuted`).
- **Pinned light work surface (`instantPrintGround()`):** every editing, planning, cast, settings
  and training work surface stays on warm light grey (`InstantPrint.ground`) in **both** macOS
  light and dark appearances so reference photographs, colour judgments and print thumbnails are
  never distorted by dark-mode contrast shifts.
- **Dark viewing surfaces:** footage comparison and cut review switch intentionally to the charcoal
  film-back surface (`.dark` scheme) so moving pictures are judged against a neutral dark surround:
  full-window **Take review** (including **Blind A/B…**) and the upper viewer/finishing band of
  **Edit** (`ProductionEditView`).
- **Prints (`InstantPrint.paper`):** media tiles, take cards, training samples, the training plan
  receipt sit on warm white paper with subtle elevation. Photos crop
  from the top so faces stay in frame; excluded training samples carry a crisp diagonal strike
  (`StrikeLine`) at reduced opacity rather than a colour tint.
- **One accent:** developing orange (`developer` / `developerButton`) marks the active selection
  border, chosen badges/primary door, face boxes and the single primary action of a screen or
  footer. Ordinary controls and links stay neutral ink.
- **Attention and state chips:** neutral grey chips (`PrintStateChip`) label ordinary states
  (*Final*, *Edited*, *Excluded*). Soft pink (`attention` / `attentionText`) appears only for
  *Needs attention* items (warnings, failed/rejected states) and idle-stop dots (`idleDot`), always
  paired with text explaining the reason.
- **Typography:** system macOS font and SF Symbols throughout, sentence case, monospaced digits
  (`monospacedDigit()`) for prices, frame counters, timecodes and counts, and monospaced text for
  logs. Trigger words use bundled **Ubuntu Sans Bold** (`UbuntuSans-Bold.ttf`, Ubuntu Font Licence
  1.0) on a peach highlight (`triggerMark`).
- **App icon (owner's choice, 2026-12-09):** a brass loupe resting on a cream print with corner
  crop marks on a graphite rounded-square plate (`app/Packaging/ConceptStudio.icon/Assets/artwork.svg`,
  compiled by `xcrun actool` into `Assets.car` with `ConceptStudio.icns` kept as fallback and DMG
  volume icon).

## Windows, workspaces and navigation

### Windows

- **Main studio window (`id: "studio"`):** hidden title bar, `980 × 680` minimum size, `1240 × 820`
  default size. Hosts Welcome when no folder is open (unless **Compute** or **Adapter library** is
  selected) and all project workspaces once open.
- **Settings (`⌘,`):** native macOS Settings window for accounts (RunPod, Hugging Face sign-in and
  separate read token, ChatGPT plan, OpenRouter, API keys/gateways, vLLM), **Shot prompts**,
  **Connect an AI app**, **Voice casting** visibility, **App updates** (Sparkle builds), **Beta reports** and the
  **Advanced user** switch.
- **ConceptStudio Help (`⌘?`, `id: "help"`):** `780 × 720` default window hosting the illustrated
  User manual (with downloadable *City Lights* practice ZIP), the searchable dual-reading
  glossary (*Plain language* / *Show me the good stuff*), training introduction and offline
  Terms/Privacy/Third-Party Licences—with the shared `ComputeWindowFooter` pinned at the bottom.
- **Full-window overlays:** **Take review** (and **Blind A/B…** inside it) and **Media viewer**
  cover the studio window while disabling and hiding the background view from VoiceOver, keeping
  the compute footer accessible.

### Opening screen (`WelcomeView`)

- **The work you left comes first.** The film or adapter opened last has a large 16:9 frame, its
  name, the scene it was left at, up to three items under **Waiting on you** and one primary
  action, **Continue** (Return). **All scenes** opens the film's home instead.
- **Films** is a grid with one tile per film, newest first. The first tile is **New film…**.
- **Adapters** follows with **Library** and **Train an adapter…**. With no adapters yet it explains
  them in one sentence and offers the practice photos.
- **First launch** replaces the large frame's contents with **Open City Lights…**, the practice film
  bundled with Help, and **New film…** beside it. Nothing on this screen asks for an account.
- **Footer:** compute status, **Open a folder…**, **Train from Hugging Face…** and **Settings**.
- A project that cannot be read keeps its place and says why. Each tile's context menu can show it in
  Finder or remove it from this screen.

### Adaptive sidebar and title strip

`StudioSidebar` adapts its width and contents to the active task:

- **Default width (`212 pt`):** shows **Project** switcher menu (**Open a folder…**, **Open
  Recent**, **New film…**, **New scene…**, **Close project** / **Leave the demo**),
  **Production** (home/resume view), **Cast & World** (with asset count), **Scenes** list (plus
  `+` **New scene** button), a divider, and the **Train an adapter** section (**Adapter library**,
  recent adapters with progress bars, **New adapter…**, or the active adapter's 9-step journey
  grouped into *Prepare training data*, *Write captions*, *Train your model*, plus a collapsed
  **Adapter folder material** disclosure for legacy *Shots* and Advanced-gated *Cockpit*).
  **Settings** stays pinned at the sidebar bottom.
- **Open scene width (`252 pt`):** opening a scene widens the sidebar, hides the lower adapter
  training links to keep focus on the cut, and expands the active scene into its shots in scene
  order (each with a hollow circle for zero takes or a filled circle once takes exist), **New
  shot**, a divider and **Edit** (showing cut duration). Selecting a shot expands its four numbered
  steps—**1 Setup**, **2 Cast & References**, **3 Staging**, **4 Takes**—and collapses the
  previous shot.
- **Title strip (`38 pt`):** shows **ConceptStudio**, the search button (a magnifying glass that opens the search
  box under it), context breadcrumb (`project › scene › shot ›
  step`), the **Advanced** toggle (when viewing a shot outside Blockout), the **Definitions**
  popover button (on shot screens and adapter training screens), and the **Demo** badge when in
  demo mode.
- **Footer (`64 pt`):** shows active context and progress (e.g., shot name + step, or sample/final
  counts in training), live operation spinner + **Cancel**, the global `ComputeFooterLine` +
  **Stop** button whenever cloud compute is active, and the single primary action button
  (**Render…** / **Render** across all four shot steps, **Export scene** in Edit, **Choose take**
  in Take review, or **Next: …** in adapter training).

### Production screens

- **Production** resumes a film. Show the newest take and any decisions under **Waiting on
  you** alongside the scenes in story order. Reordering scenes changes playback order.
  Keep dismissal and reminder choices local.
- **Screenplay** pairs a passage with the shots that cover it. Let the user follow a link
  in either direction. Keep uncertain links visible for review after a rewrite.
  **Review cut…** shows which passages play, which have a plan and which need a shot.
- **Cast & World** separates people, outfits, props and places. Keep the selected
  appearance, its pictures and the RefPack token count together. Show which changes
  travel with a World version. Voice casting distinguishes a chosen voice from
  a recording of one line.
- **Shots** uses three columns with the widest space in the centre. On **Setup**,
  the left side holds the shot name, aspect ratio, resolution and duration. Keep creative
  direction in the centre and readiness and price on the right. Advanced moves frame and
  timing controls into Generation alongside the model and speed controls.
  **Cast & References** shows scene assignments and shot overrides. **Staging** pairs
  the frame wells with Blockout and the blocking guides, including **Full scene**.
  **Takes** distinguishes the selected card from the performance playing in the edit.
- **Take review** uses a shared clock and dark surround. Keep picture choice and
  the **Listen** selector independent. Make repairs, recorded performances and local
  sound mixes traceable to their source. In **Blind A/B…**, hide recipes, seeds, timings
  and costs until the user saves a verdict and reveals the pair.
- **Edit** keeps the placement strip visible below the dark viewer. On short windows
  the finishing column scrolls separately. Preview changes in **Review cut…** before
  committing them to the scene.
- **Compute** distinguishes Serverless jobs from hourly rentals. Show which operation
  a stop will affect and whether a result still needs collecting.

## Menus and keyboard model

All shortcuts below are verified against `ConceptStudioApp.swift`, `ShotsUndoCommands.swift`,
`TakeReview.swift`, `TakeReviewTransport.swift`, `FilmSearchView.swift`, `SceneCutViewer.swift`, `SceneSplit.swift`,
`ReviewView.swift` and `ShotsTimelineView.swift`.

| Context | Shortcut | Action |
| --- | --- | --- |
| **File menu** | `⌘N` | **New scene…** (also lists New production…, New adapter…, New adapter from Hugging Face dataset…, Try the demo) |
| **File menu** | `⌘O` | **Open project…** (plus **Open Recent** submenu) |
| **File menu** | `⌘S` | **Save project** (or **Save caption** when editing a caption) |
| **File menu** | `⌘⇧W` | **Close project** |
| **Go menu (productions)** | `⌘⌥1` / `⌘⌥2` / `⌘⌥3` / `⌘⌥4` / `⌘⌥5` | **Production** / **Cast & World** / **Scene Shots** / **Scene Edit** / **Screenplay** when available |
| **Go menu (training)** | `⌘1`–`⌘9`, `⌘[` / `⌘]` | Training journey steps; Back / Next within the training journey |
| **Go menu** | `⌘0` | **Shots** for the selected scene or adapter workspace |
| **Edit menu** | `⌘F` | **Find…**: on the Screenplay page, **Find in Script**; elsewhere the same as **Search film…** |
| **Edit menu** | `⌘⇧F` | **Search film…** (**Search captions…** when only a training set is open), also the magnifying glass in the title strip |
| **Edit menu** | `⌘Z` / `⌘⇧Z` | **Undo** / **Redo**, with the change named: first what was typed in the text field in use, then the film’s latest change on any screen |
| **Edit workspace** | `Space`, `J` / `K` / `L`, `⌘B` | Play/pause; shuttle reverse/pause/forward up to 4× (or step back 1 frame if reverse playback is unavailable); **Split** |
| **Take review** | `Space`, `←` / `→`, `I` / `O`, `⌘↩`, `Esc` | Play/pause both reels; step 1 frame; mark In/Out; **Choose** active take; close Take review |
| **Blockout** | `Space`, `←` / `→`, `Home` / `End`, `Delete`, `Esc` | Play/pause; step frame; jump start/end; delete selection; cancel drag or clear selection |
| **Training screens** | `⌘↩`, `Space` (Review), `←` / `→` (Media viewer / clip trim) | Screen's primary action; open full-size Media viewer; step items/frames |
| **App & Help** | `⌘,`, `⌘?`, `⌘Q` | **Settings…**; **ConceptStudio Help**; **Quit** (also bound on first-launch sheet) |

Actions that start hourly GPU billing (**Rent GPU**) deliberately carry **no** keyboard shortcut.

## Progressive disclosure, confirmations and failure paths

- **Progressive disclosure without data loss:**
  - **Advanced** (title strip toggle on shots, synced with **Settings → Advanced user**) starts off
    and persists per Mac. Hiding it preserves all non-default values; active overrides that change
    what will render (such as LTX **Draft** or custom beat timing) stay visible.
  - Contextual controls appear only when their precondition holds: **Shape** on a new film versus
    **Cast** on an existing film with casts; **Serverless quality** only on H3 Ref2VA shots;
    **Appearance** and **Name…** only once an asset has two looks; **Through** and **Reroll last
    take with a new seed** only when eligible in the serverless review; **Worn by** on outfits in
    **Scene cast…** versus **Wears** on characters in **Cast & References**.
- **One layout grammar:** flat `StudioSection` headings, column forms and dividers—never decorative
  stacks of nested cards. Paper surfaces are reserved for prints and receipts.
- **Window alerts with safe defaults (`StudioPrompt`):** discarding unsaved caption drafts,
  raising a spending limit, stopping with uncollected results or closing/quitting with running
  work present non-blocking SwiftUI alerts where `Return` selects the safe choice (*Keep editing*,
  *Cancel* for raising spend, *Stop and quit* / *Collect pending outputs* when billing or
  uncollected work is at risk). Quitting with running compute offers *Keep the cloud GPU running*,
  *Leave and check RunPod* or *Leave both running* only where safe, stating hourly rate, spend,
  watchdog status and the result collection deadline.
- **One failure path (`StudioFailureAlert`):** blocking failures raise the window alert (with
  specialised **Manage usage** routing for ChatGPT plan limits); progress, warnings and
  recoverable states stay inline beside the control that triggered them.

## Accessibility and operating copy

- **VoiceOver and keyboard focus:** every control, sidebar row, shot step badge, take status dot
  and Blockout stage element carries explicit accessibility labels, values and selection traits.
  Contextual **Definitions** popovers support mouse hover, click and keyboard focus (`Space` /
  `Return` to open, `Esc` to close).
- **No colour-only states:** chips, chosen checkmarks, badges and warnings pair colour with words
  or icons.
- **Honest, plain copy:** sentence case; US dollars formatted consistently (`StudioMoney`); demo
  and simulated states carry the persistent **Demo** badge and never claim live inference or
  training quality.

## Visual verification boundary

Offscreen SwiftUI snapshots (`scripts/render-app-preview.sh`, `ManualFeatureScreens.swift`,
`ManualStateChecksTests.swift`) verify layout, control visibility and light/dark framing at
`980 × 680` and `1240 × 820`, and `scripts/manual.py` verifies manual labels, figures and glossary
parity. Offscreen renders do not prove live window interaction, Finder/Dock events, VoiceOver
traversal, Photos permissions or signed sandbox execution; live verification status belongs in
[APP-STATUS.md](docs/APP-STATUS.md) and [ROADMAP.md](../ROADMAP.md).
