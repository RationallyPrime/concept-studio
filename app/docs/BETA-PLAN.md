# ConceptStudio private-beta plan

> **Historical plan (December 2026; implemented through v1.1–v1.2).** Slices B1 (Sparkle Developer
> ID updates), B2 (OTLP usage and crash reporting), B3 (offline terms, privacy, model licences and
> non-guarantee spending notices) and B5 (LTX-2.5 rendering) landed on `main` and shipped in signed,
> notarised releases `v1.1.0` and `v1.2.0` (including the first public Sparkle update). For current
> operations, release steps and remaining live checks see [RUNNING.md](RUNNING.md),
> [APP-STATUS.md](APP-STATUS.md) and [ROADMAP.md](../../ROADMAP.md). Owner rulings are preserved
> verbatim as [ADR-0007](../../docs/ADR-LOG.md#adr-0007--sharing-the-app-licences-the-spending-guard-and-telemetry).

## Summary

A handful of people the owner knows install ConceptStudio from a disk image and use it with
their own accounts. Their copy updates itself when a fix ships. If they agree, it tells us
which parts they used and where it crashed, and nothing about their pictures, prompts or names.
Before they rent a GPU they have read, once, what the app does and does not promise.

Three slices of code get there: telemetry (B2), updates (B1) and terms (B3), built in that
order. A fourth piece (B4) is a list of checks for the GPU acceptance session, with code only
where a check fails. The second render model (B5) is LTX-2.5, chosen by the owner on
2026-12-09; its build has its own plan, `app/docs/LTX-RENDER-PLAN.md`.

The owner's rulings of 2026-12-08 are recorded verbatim as ADR-0007 (`docs/ADR-LOG.md`).
**Proposal** applies to everything else here: file names, event names, wording, order.
The owner answered the plan's five questions on 2026-12-09; the answers are at the end.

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

### B2 — Usage and crash reports (L)

Built first, so the GPU acceptance session produces the first real traces.

**What the user gets.** One switch, "Share usage and crash reports", shown on first
launch and in Settings. Beside it, a plain list of what is sent and a "Show what was sent"
disclosure with the last events as they left the Mac.

**Where it goes.** A Logfire project in the US region. The proposal is a project used for
nothing else, not the existing `concept-studio` project that holds the owner's own pod traces;
owner decision 4 leaves that choice open. Either way a write-only token is put into release
builds at build time from the build machine's environment. It is not committed. It can still be
extracted from the app, which is the reason for proposing a separate project. Debug builds
send nothing unless that variable is set.

**How.** OpenTelemetry's protocol (OTLP over HTTP, JSON) sent directly with `URLSession`: usage
events as spans, crash and hang diagnostics as log records, to Logfire's OTLP endpoint for the US
region. The plan first proposed the official `opentelemetry-swift` SDK. The spike built both; the
SDK added three packages, about a minute of dependency resolution and about 11 MB to a release
executable for a small closed set of events, so the direct route was built. The measurements
are in `APP-STATUS.md`.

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
- A clean quit is saved and reported at the next launch, because a request started while the app
  is quitting does not get out. A quit after which the app is never opened again is not reported.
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
  end reasons. Built 2026-12-09 (owner decision 10): `concept-studio-app-beta` in the
  `concept-studio` project.

Owner decisions 1 and 4 apply: on by default behind the first-launch sheet, stored in the US region.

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

Owner decisions 2 and 3 apply: Developer ID build only behind a build flag, feed on GitHub Releases.

### B3 — Terms, licence notices and the spending disclaimer (M)

**First launch.** One sheet, "Before you start", in plain language: what the app is, the
points below in a few lines each, the telemetry switch from B2, links to the full texts, and
Continue. It carries a version and comes back when the terms change. The full texts are
`TERMS.md` and `PRIVACY.md` in the repository, also reachable from Help.

Observed 2026-12-09 on the B2 sheet: while it is up the app does not quit. The Quit command
did nothing and a quit request from outside came back cancelled, with no rental and no
project open, so the ways out are Continue and Force Quit. That is tolerable while the sheet
only carries the sharing switch. Once Continue means accepting the terms, a person who does
not accept needs an ordinary exit. The owner approved a Quit button beside Continue
(decision 7 below), and it is built on the B2 sheet.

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

Owner decision 5 applies: Continue on the sheet is the acceptance. A reading by someone legally trained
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
use it non-commercially. The owner chose **LTX-2.5** on 2026-12-09 from a table of open-weight
candidates. The app already trains LTX-2.5 adapters; nothing renders with it yet.

The build plan is `app/docs/LTX-RENDER-PLAN.md`. In short: a pod proof first, because whether
the pinned ComfyUI runs LTX-2.5 and whether the app's adapters load there are unmeasured; then
LTX weights and a graph on the render image; then the model choice on the shot page, for Clips
with keys, sound and an adapter. Long takes, picture references and repairs stay H3-only in
the first version. It needs its own GPU test and does not block the first beta build for
testers who may use H3.

## Order

1. B2 telemetry, B3 text drafting alongside it.
2. B1 Sparkle.
3. B3 sheet and notices.
4. GPU acceptance session, with B4 and the still-open P4–P6 checks, on a build that has B1–B3.
5. Cut the beta release: tag, disk image, appcast.

B2 and B1 both change `build-app.sh`, so they run one after the other, not side by side.

## Owner decisions

Decided 2026-12-09 ("Recommendation on all five"; recorded in ADR-0007 and ADR-0005).

1. **Telemetry is on by default for the beta.** The first-launch sheet shows the switch
   already on, and nothing is sent until the user has pressed Continue on that sheet. The
   default is decided again before a public release.
2. **Sparkle ships in the Developer ID build only,** behind a build flag in one file, so an App
   Store build leaves it out. ADR-0005 carries this as a clarification and is otherwise
   unchanged: the app stays sandboxed and its own code starts no process.
3. **The update feed is on GitHub Releases in this repository.** Moving later is possible: one
   last update on the old feed points builds at the new one.
4. **Logfire: US region; the project is the one open point.** The owner pointed at his existing
   `concept-studio` project ("one already exists"), which is in the US region, so the privacy
   text says the data is stored in the United States. This plan recommended a project used for
   nothing else, because the write token can be extracted from the app and would otherwise
   let anyone write into the project that holds his own pod traces. Which of the two it is
   goes back to him once. No code depends on it: a release build is given an endpoint and a
   token from the build machine's environment.
5. **The terms are accepted on the single first-launch sheet,** where Continue is the
   acceptance, shown again only when the terms change.

6. **The second render model is LTX-2.5** ("LTX 2.5", 2026-12-09). Its plan carries four
   further questions of its own.

7. **The first-launch sheet has a Quit button beside Continue** ("Yes, add the Quit button",
   2026-12-09). macOS does not quit an app while the sheet is up, so without the button a
   person who does not want to continue has only Force Quit. It is built on the B2 sheet and
   stays when B3 adds the terms.

8. **Sharing stays on by default, on the basis of legitimate interest, and the reports are no
   longer called anonymous** ("Keep it on", "We obviously change the anonymous wording and we
   state the basis as legitimate interest", 2026-12-09). The second reviewer found that a
   switch that starts on is not valid consent under European rules and that a persistent
   install ID makes the reports pseudonymous. The switch now reads "Share usage and crash
   reports". Retention was left to the session ("just pick a sensible default"): the privacy
   text says 30 days, which is what Logfire keeps on its Personal and Team plans. Decision 1
   still holds: the default is decided again before a public release.

9. **No further in-app warning about H3 on rented computers in excluded places** ("Nah",
   2026-12-09). The H3 licence does not say whether its Excluded Territories are judged by
   where the person is or by where the rented computer is. The terms say so and the licence
   notice names the territories; the app adds nothing beyond that.

10. **The Logfire dashboard is built now, not once testers are on** ("Now", 2026-12-09). It
    reads only the app's own reports (`service.name = concept-studio-app`): launches, installs,
    the share of sessions that ended cleanly, builds in use, the training-step funnel, why
    rentals ended, training and render outcomes, failed operations, and crash and hang
    reports.

11. **Sample images during training come back, later** ("Yes but it can wait", 2026-12-09).
    The closed pull request #63 had them behind Advanced; its other half, stopping the
    tracking of a rental, is not part of this decision.

Point 4 is settled in practice: on the owner's word ("you may create the logfire token",
2026-12-09) the write token was made in his existing `concept-studio` project. A separate
project later needs only a new token.

## Not in this plan

- The Mac App Store build itself.
- Measured prices in place of "Unmeasured", and month totals across Macs.
- Changes to the pod images or the pod watchdog, unless a B4 check fails.
- The second render model's build, which is planned in `app/docs/LTX-RENDER-PLAN.md`.
- Onboarding changes. The owner rates the Welcome screen as quite good.
