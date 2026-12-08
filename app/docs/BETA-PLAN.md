# ConceptStudio private-beta plan

## Summary

A handful of people the owner knows install ConceptStudio from a disk image and use it with
their own accounts. Their copy updates itself when a fix ships. If they agree, it tells us
which parts they used and where it crashed, and nothing about their pictures, prompts or names.
Before they rent a GPU they have read, once, what the app does and does not promise.

Three slices of code get there: telemetry (B2), updates (B1) and terms (B3), built in that
order. A fourth piece (B4) is a list of checks for the GPU acceptance session, with code only
where a check fails. A second render model (B5) is decided, but it gets its own plan once the
owner has picked the model.

The owner's rulings of 2026-12-08 are recorded verbatim as ADR-0007 (`docs/ADR-LOG.md`).
**Proposal** applies to everything else here: file names, event names, wording, order.
Five questions for the owner are at the end; B1 and B2 each wait on one of them.

Source references are relative to `app/Sources/ConceptStudio/` unless they begin with `app/`,
`pod/`, `scripts/` or `docs/`, and describe `main` at `14928a0`.

## What is already there

| Area | What to carry forward |
| --- | --- |
| Packaging | `scripts/build-app.sh` builds with SwiftPM, assembles the bundle by hand, writes Info.plist from a heredoc, signs with hardened runtime and the sandbox entitlements, notarises and staples. `scripts/build-dmg.sh` makes the notarised disk image. The marketing version comes from `Resources/Version.txt`. **`CFBundleVersion` is the constant `1`.** |
| Sandbox | Entitlements: app sandbox, network client and server, user-selected read-write, app-scope bookmarks, Photos (`app/ConceptStudio.entitlements`). ADR-0005 keeps the app sandbox-compatible "so the Mac App Store stays an option" and names "no subprocesses". |
| Releases | GitHub releases exist through `v0.7.0`; the installed build is 0.9 with no tag. Release copies are archived by hand under `~/Projects/ConceptStudio-releases/`. |
| Pod tracing | Pods already trace to Logfire when the user saves their **own** "Logfire diagnostics token" (Settings → Advanced; `GPU/GPUProvider.swift:201`, `GPU/GPUWorkspace+Secrets.swift:41`, `pod/agent/src/podagent/telemetry.py`). That is the user's pods reporting to the user's project. It is a different thing from this plan's telemetry and stays as it is. |
| Errors | User-facing failures are one case, `StudioError.message(String)`, shown through `session.errorMessage` (`StudioProject.swift:490`, `StudioSession.swift:170`). The text often holds file names and titles, so it can never be sent. |
| Quit guard | `StudioAppDelegate.applicationShouldTerminate` asks before quitting while cloud work runs (`AppLifetime.swift:434`). An update that relaunches the app must go through it. |
| Spend guard | Mac-side budget, idle stop and quit warning (ADR-0003), plus the pod's own watchdog since v0.6.0, which stops the pod through RunPod when the Mac is gone (`pod/agent/src/podagent/watchdog.py`, `GPU/PodWatchdog.swift`). On Community Cloud the pod never receives a key, so only the Mac can stop it. ADR-0003 still lists live Secure Cloud self-stop as awaiting a GPU check. |
| Licence notices | Every model in `Resources/Training/model-table.json` carries a `license` record with a notice and a `show_notice` flag. The MiniMax H3 notice does not name the licence's Excluded Territories and is not shown. |
| First run | `WelcomeView.swift` is the launcher; `StudioIntroduction.swift` is the owner's explanation on Images. There is no first-launch sheet and no terms text anywhere in the app or repository. |

## Slices

Each slice ends with something a person can do. Sizes are S/M/L as in the production plan.

### B2 — Anonymous usage and crash reports (L)

Built first, so the GPU acceptance session produces the first real traces.

**What the user gets.** One switch, "Share anonymous usage and crash reports", shown on first
launch and in Settings. Beside it, a plain list of what is sent and a "Show what was sent"
disclosure with the last events as they left the Mac.

**Where it goes.** A new Logfire project used for nothing else, not the existing
`concept-studio` project that holds the owner's own pod traces. A write-only token for that
project is put into release builds at build time from the build machine's environment. It is
not committed. It can still be extracted from the app, which is why the project is separate
and the token can only write. Debug builds send nothing unless that variable is set.

**How.** The official `opentelemetry-swift` SDK with its OTLP/HTTP exporter, traces and logs,
to Logfire's OTLP endpoint for the project's region. Start with a short spike: the SDK builds
under our SwiftPM script, runs in the sandbox, and one span arrives in Logfire.

**Privacy by construction.** Call sites cannot pass free text. Events are a closed set of
cases, and their attributes are enums, counts, booleans and durations. No API on the telemetry
type accepts a `String` that came from the user or the file system. That rule is what the
tests pin.

Sent with every event: app version and build, macOS version, chip family, a random install ID
kept in preferences (the user can reset it), and a per-launch session ID.

Never sent: file or folder paths, project, scene, shot or adapter names, triggers, captions,
prompts, picture or clip contents, error message text, account names, API keys, pod IDs,
Hugging Face repository names.

**Events (proposal).**

| Event | Attributes |
| --- | --- |
| App launched / quit | clean or unclean previous exit, session length |
| Project opened | kind (adapter, production, demo) |
| Training step reached | step (the nine names), base model id from the model table |
| Captioning run | provider prefix (`google:`, `anthropic:` …), image count bucket, written/failed counts, critic on/off |
| Rental started / ended | GPU type, Secure or Community, image (training, render, production), end reason (user, idle, budget, error), minutes bucket |
| Training run ended | base model id, outcome, minutes bucket |
| Render submitted / ended | route (first/last-frame, reference, repair, finish), outcome, seconds bucket |
| Scene exported | outcome |
| Operation failed | operation name (a fixed list), Swift error type name |
| Update installed | from build, to build |

**Crashes.** Three parts.

- An unclean-exit flag: set at launch, cleared on a clean quit. The next launch reports it, so
  the crash rate is known at once.
- MetricKit crash and hang diagnostics (available on macOS 12 and later), forwarded as one log
  record each on a later launch: signal, exception type and the call-stack tree, which is
  addresses and binary UUIDs. Formatted exception messages are dropped, because they can hold
  paths. How long macOS takes to deliver a diagnostic is not something I could confirm; the
  spike measures it.
- Debug symbols: the release build keeps its dSYM beside the archived release copy, and a
  small script turns a reported stack into function names.

**Behaviour.** Nothing is sent before the user has seen the switch. With the switch off there
are no requests to Logfire at all. Sending never blocks the interface, never retries without
bound, and a failed send is dropped.

**Done when**

- With the switch on, a launch, the demo project and a deliberately crashed debug build show
  up in the Logfire project with the attributes above and nothing else.
- With the switch off, a transport spy sees zero telemetry requests across the same actions.
- "Show what was sent" lists exactly what the spy saw.
- A reported crash stack resolves to function names with the kept dSYM.
- A Logfire dashboard shows launches, crash-free sessions, the training-step funnel and rental
  end reasons. I build that one once data flows.

Waits on owner question 1 (on or off by default) and question 4 (the Logfire project).

### B1 — Updates with Sparkle (M)

In the first build that is handed out. A tester on a build without it has to reinstall by hand.

**What the user gets.** "Check for Updates…" in the app menu, an automatic daily check that
can be turned off in Settings, and Sparkle's standard update window with release notes.

**Build and signing.**

- Sparkle 2 (2.10.x) as a SwiftPM binary dependency.
- `build-app.sh` copies `Sparkle.framework` into `Contents/Frameworks` with its symlinks
  intact, and adds the matching run path.
- Sign inside out, never `--deep`: the framework's Installer service, Downloader service
  (keeping its entitlements), Autoupdate, Updater app, then the framework, then the app with
  our entitlements. Notarisation must still pass.
- Info.plist gains the feed URL, the public update key and
  `SUEnableInstallerLauncherService`. The Downloader service stays off: the app already has
  the network-client entitlement.
- Entitlements gain the two mach-lookup exceptions Sparkle's sandbox guide names
  (`is.conceptstudio.app-spks` and `-spki`).
- `CFBundleVersion` becomes a number that rises with every release build. Sparkle compares it.
  Proposal: the UTC build time as `yyyymmddHHMM`.
- Debug builds do not start the updater.

**Publishing.** A new `scripts/publish-release.sh` takes the notarised app, makes the update
archive, signs it with the update key, writes the appcast with Sparkle's `generate_appcast`,
and uploads both to a GitHub release. Release notes are a short HTML file per release.

**The update key.** Sparkle's `generate_keys` makes an EdDSA key pair once and keeps the
private half in the login Keychain of the Mac that cuts releases. Creating it is done with the
owner present, and the private key is backed up somewhere he chooses.

**Running rentals.** An update relaunch goes through the existing quit guard. With a pod
running, the user sees the same prompt as on quit, and the pod's watchdog keeps its limits
while the app restarts.

**Done when**

- A release build N installed from the disk image finds a published N+1, installs it and
  relaunches without a Gatekeeper prompt.
- After the update the app is still sandboxed, recents reopen and Keychain items read.
- With a rental running, "Install and Relaunch" shows the quit prompt first.
- The disk image and the app both pass notarisation and `spctl` with the framework inside.

Waits on owner question 2 (ADR-0005) and question 3 (where the feed lives).

### B3 — Terms, licence notices and the spending disclaimer (M)

**First launch.** One sheet, "Before you start", in plain language: what the app is, the
points below in a few lines each, the telemetry switch from B2, links to the full texts, and
Continue. It carries a version and comes back when the terms change. The full texts are
`TERMS.md` and `PRIVACY.md` in the repository, also reachable from Help.

**What the terms say.** I draft the text; the owner approves every word before it ships.

- The software is MIT-licensed and provided as is.
- **GPUs are rented from RunPod with your account and your money.** The budget cap, the idle
  stop and the quit warning are conveniences, not guarantees. We do not run RunPod, your
  network or your Mac, and we cannot know whether the limits you set match what you meant.
  A stopped pod still costs a storage fee until it is removed. On Community Cloud the stop
  only works while ConceptStudio is open. RunPod's console is the record of what is running.
- **Model licences are yours to follow.** Each model has its own licence, linked in the app.
  The MiniMax H3 licence does not allow use in the EU, the UK, South Korea or the USA. Adapters
  trained on a model fall under that model's licence. You are responsible for your use.
- **What you make is yours and your responsibility,** including having the right to use the
  pictures and clips you train on.
- **Your data.** Pictures, clips and captions go to the model provider you choose and to your
  rented GPU. We receive none of them. Then the telemetry list from B2, word for word.

**In the app.**

- The H3 records in `model-table.json` name the Excluded Territories, and the notice is shown
  wherever an H3 training run or H3 render pod is first started.
- The spending sentence appears where money starts: the rental confirmation and the Compute
  view. Short there, complete in the terms.
- The wording "guarantee", "ensures" or "will stop" does not describe the guard anywhere in
  the app or `app/docs/RUNNING.md`.

**Done when** a new user sees the sheet once, can read both full texts from Help, and meets
the H3 notice before their first H3 rental; and the owner has approved the texts.

Waits on owner question 5 (how the terms are accepted). A reading by someone legally trained
before any public release is worth its small cost; it is not needed for a beta among friends.

### B4 — Guard checks in the GPU acceptance session (S)

No code unless a check fails. Each result is recorded in `app/docs/APP-STATUS.md`, and ADR-0003's
"awaits a bounded GPU check" line is closed or kept accordingly. The bar is ADR-0007's: it
works as designed in these cases. What cannot be made to work is disclosed in the terms.

On Secure Cloud, with the training image and again with the production image:

1. Quit ConceptStudio mid-run. The pod stops by itself after the idle limit; the finished
   result is still on the disk; reopening the app recovers it.
2. Turn the Mac's network off mid-run. Same outcome.
3. Set a cap a few cents above current spend. The pod stops at the cap and refuses new work.
4. Close the lid for longer than the idle limit.
5. Launch the app with a pod running that its local records do not know. It is found and shown.
6. "Keep 30 min longer" extends the training GPU and the pod honours it. Confirm what the
   button does for a render pod and make the label say so.

On Community Cloud: the rental screen states that the stop depends on the app being open.

### B5 — A second render model (own plan)

Decided in ADR-0007: at least one render model besides H3, under a licence that lets anyone
use it non-commercially. Which model is the owner's choice. Next step is mine: a short table
of candidates with the licence text that matters (territories, non-commercial use, what it
says about adapters), what the app already has for each (LTX-2.3 and 2.5 are already trained
by the app), and what wiring a render route would take. The build plan follows his pick. It
needs its own GPU test and does not block the first beta build for testers who may use H3.

## Order

1. B2 telemetry, B3 text drafting alongside it.
2. B1 Sparkle.
3. B3 sheet and notices.
4. GPU acceptance session, with B4 and the still-open P4–P6 checks, on a build that has B1–B3.
5. Cut the beta release: tag, disk image, appcast.

B2 and B1 both change `build-app.sh`, so they run one after the other, not side by side.

## Open owner decisions

1. **Is telemetry on or off until the user chooses?** On by default means the first-launch
   sheet shows the switch already on, and nothing is sent until the user has pressed Continue
   on that sheet. Off by default means the user must turn it on. On by default gets data from
   nearly every tester, and the sheet makes it hard to miss; its cost is that a careless
   click-through shares data the person did not think about. Off by default is the stricter
   reading of European privacy rules and the more modest stance; its cost is that few people
   turn such switches on, and five testers may yield one. In October I suggested off by
   default for public releases, before there was a first-launch sheet to put the switch on.
   **Recommendation: on by default for the beta, shown on the sheet, and decide again before a
   public release.**
2. **Sparkle and ADR-0005.** That decision keeps the app sandbox-compatible so the Mac App
   Store stays possible, and says "no subprocesses". Apple does not accept Sparkle in App
   Store apps, and Sparkle installs updates with its own helper programs inside the app
   bundle. The app's own code still starts no process, and the sandbox stays on.
   **Recommendation:** allow Sparkle in the Developer ID build only, behind a build flag in
   one file, so an App Store build leaves it out; record that in ADR-0005 as a clarification.
   The alternative is no automatic updates, with every fix sent by hand.
3. **Where the update feed lives.** The address is written into every shipped build.
   **Recommendation:** GitHub Releases in this repository, which already holds the releases
   and costs nothing. Its weakness is that the address depends on the repository's name and
   on GitHub. A domain the owner controls would be independent of both, but there is none for
   ConceptStudio today. Moving later is possible: one last update on the old feed points
   builds at the new one.
4. **The Logfire project for app telemetry.** It needs a new project and a write-only token in
   the owner's Logfire organisation, in whichever region that organisation is in.
   **Recommendation:** a project named `concept-studio-app`. Creating it and its token is the
   owner's to do or to approve; if the organisation is in the US region, the privacy text says
   the data is stored there.
5. **How the terms are accepted.** **Recommendation:** the single first-launch sheet, where
   Continue is the acceptance, shown again only when the terms change. The alternative, a
   link in Help with no sheet, is lighter but leaves no moment at which the user was told
   about spending and licences.

## Not in this plan

- The Mac App Store build itself.
- Measured prices in place of "Unmeasured", and month totals across Macs.
- Changes to the pod images or the pod watchdog, unless a B4 check fails.
- The second render model's build (B5 names only the next step).
- Onboarding changes. The owner rates the Welcome screen as quite good.
