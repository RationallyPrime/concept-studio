# ConceptStudio app status

**29 December 2026** · The [source version](../Sources/ConceptStudio/Resources/Version.txt) is **1.2**.
The [published installer](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0) is **1.2** (`73939d72`).
It is signed and notarised, and an installed 1.1 [updated itself to it](#the-first-public-update) from the public
feed. The first two changes after `v1.2.0` were keeping Studio open when a project folder
is sent to a running app (#423, [see below](#upgrade-rehearsal-2026-12-28)), and pinning smaller,
screened Serverless images for all three native H3 roles (#424,
[native-h3 screening](../../pod/images/native-h3/README.md#runpod-serverless-screening)). See the [roadmap](../../ROADMAP.md) for later changes to the screenplay, connector, rendering and repair tools. The
December checks below used source builds, app components or cloud workers; a fresh clean-Mac
installation and a paid take from the released 1.2 app still need verification.

An earlier private build checked on 16 December (**0.9**, `202612151318`) confirmed bundled
third-party notices matched `THIRD-PARTY-LICENSES.md` byte for byte (Sparkle, Yams and ONNX
Runtime; SFace downloads separately). Opening those notices on a clean Mac is still owed.

For the next check, reopen the kitchen shot, switch H3 → LTX → H3, and verify the camera,
text, trim and model-specific requirements. Compare the chosen take with the rehearsal on
one clock. Choose **Use these settings** to make an editable draft and save a short movement
from the take into Cast & World. These paths have fixture coverage. The [LTX queue](SERVERLESS-RENDER.md#16-december-2026--worker-screening)
returned two matching text-based clips. Later [screenings](SERVERLESS-RENDER.md#screening-the-render-queues)
cover Ingredients and Pixel 2× on Serverless. These worker runs are separate from
the kitchen walkthrough above.

The shared model table lists **26 models and 27 model/trainer
pairings**, including **seven verified recipes**. Krea 2 offers musubi-tuner and an unverified AI
Toolkit pairing; the other unverified models remain under Advanced user. The default GPU images
include SeedVR2 restoration and report the services each image can run.
[Get started](RUNNING.md), explore [captioning](CORE-STATUS.md),
[GPU services](../../pod/docs/POD-STATUS.md) and [serverless rendering](SERVERLESS-RENDER.md),
or see [published images](../../pod/images/README.md).

## Training and filmmaking on main

**Teach a prop action.** In the standard H3 recipe choose **Training → Pair photographs… → Prop action**.
Supply the character first, the item second and a third photo showing the result. Write the action
in your own words using `<Subject 1>` for the person and `<Subject 2>` for the prop. Check each saved
caption before training. The paired dataset and pruned Ref2VA selection have passed an offline
two-example test. Transfer quality has yet to be measured on held-out actors and props.

**Train an adapter.** With the standard H3 recipe, open **Training → Pair photographs… →
Outfit change**. Provide a person, an outfit on another wearer and a separate target photo
of the first person wearing that outfit. Saving the set selects pruned Ref2VA. Review the captions.
Enable **Draw sample pictures at each checkpoint** to compare four fixed prompts before
and during training. Drawing samples adds billed GPU time. In **Monitor → Sample pictures**,
choose **Keep this checkpoint** while the weights are still available. This protects a copy
on the run’s storage. The grid can still show pictures from a checkpoint that has been pruned.

A four-step GPU check used one synthetic example. The trainer pruned the original step 2
file. The adapter used for comparison had the same SHA-256 as the protected copy.
The successful rental took 644 seconds from request through training, comparison and shutdown.
Its estimated US$0.49 includes temporary disk and excludes an earlier failed attempt. The AI Toolkit
template with captioning now uses the trainer fix from `eabce272`.

In a separate offline SwiftUI replay, all 20 cells selected the right row. Steps 3 and 4
repeated the same four pictures, leaving 16 distinct images. These checks established checkpoint
recovery. The pictures showed no clear improvement in clothing transfer.

**Budget for sample pictures.** On one RTX PRO 6000 Blackwell Server Edition, two three-step
Ref2VA fittings used the same synthetic example, once with samples off and once with them on.
Four 1024 × 1024 pictures at 20 sampling steps took 17–18 seconds to draw per row. After dataset
caching, the run with samples took 123.4 seconds versus 20.2 without. That extra time included
45.8 seconds before the first training step and 57.4 seconds across the three checkpoint rows.
The app allows about 46 seconds up front and 19 seconds per checkpoint for this setup. At
US$2.69/hour, the usual 3,000 steps with a checkpoint every 300 would add about four minutes
and US$0.18 for 44 pictures. This is a projection from a short run. Model loading, dataset
caching, training and storage are separate. Other configurations show a picture count only.

**Make a picture.** Use **Make or edit with AI…** on a Cast & World asset or picture,
shot frame, plate or training set. Sunburst, Flare and Nano Banana 3 use your API key
directly from the Mac. See [picture preparation](IMAGE-GENERATION-PLAN.md).

**Start a scene.** [H3 Image](manual/Manual.md#make-a-starting-picture-with-h3-image)
runs on Serverless in current source. A saved visual RefPack can guide a still.
Animation is priced separately. A live comparison
confirmed that both video jobs received the exact chosen picture. In this one test, FL2VA
with the first frame alone held the framing more closely than Ref2VA with the cast attached.
The workflows used different checkpoints and prompts. See the [H3 queue guide](SERVERLESS-RENDER.md).

**Mix models in one edit.** Two [LTX-2.5 clips](LTX-RENDER-PLAN.md#implementation-status-13-december-2026)
used the same first and last frames on an isolated GPU. One used an adapter trained for
32 steps. The other left it off. Both movies returned 121 frames at
24 fps with stereo sound. All 1,152 adapter pairs loaded and the pixels changed, but the
gold chevrons from training never appeared. Human likeness remains untested.
A separate test used the app’s editing code to reopen a mixed H3 and LTX cut and export
FCPXML and a 602-frame H.264 movie with stereo audio. That experiment used a rental. For the current route see the [Serverless screening](SERVERLESS-RENDER.md#screening-the-render-queues).

In **Take review**, pressing Play while two saved movies were still loading started both once
ready. The offline check used muted playback. Both 175-frame reels stopped on frame 174,
and marking the full take produced a valid repair range.

**Accounts and cost.** The [demo](RUNNING.md#first-run-the-offline-demo) simulates training.
Cloud jobs use [your RunPod account](RUNNING.md#a-real-project). Gated weights require Hugging Face access.
For [Paper Ferry](SERVERLESS-RENDER.md#twenty-seconds-on-the-queue-and-a-pod), three accepted
requests on ready workers reached the Mac in 84–89 seconds. Execution alone was estimated at
US$0.081–0.085 per take. Startup, idle time and storage can add to the bill. The first request
on a fresh account remains unmeasured.

## Distribution & beta readiness snapshot (2026-12-13)

- **On `main`**, the Developer ID updater requires `--with-sparkle`. The beta reporting switch
  starts on. Reports require **Continue** and a configured build. The [first-launch guide](RUNNING.md#before-you-start)
  explains how to opt out. Other changes include offline terms,
  privacy notice, bundled [third-party licences](../../THIRD-PARTY-LICENSES.md), H3 licence
  notices, Community Cloud and render idle-limit disclosures and non-guarantee spending
  disclaimers (B3/C4, #226), clean-account preflight and first-open serverless token fixes
  (C1, #215), serverless recovery lifecycle tests and navigation race fixes (C2, #224),
  serverless RefPack builds with Mac-side media preparation, and serverless H3 generation,
  repair and finishing with pinned Hub RefPack reuse and matched 20-second queue vs pod
  delivery checks ([SERVERLESS-RENDER.md](SERVERLESS-RENDER.md), #228).
- **Locally verified (Developer ID app signing & packaging, non-notarised, never launched):**
  `scripts/tests/test-build-app.sh` and `scripts/tests/test_publish_release.py` (4/4) passed.
  In addition, two sequential `--with-sparkle` release builds from `29a50e34` (`v0.9`,
  `202612130345` → `202612130348`) were signed with the Developer ID Application identity
  (timestamped, hardened runtime) and locally verified for deep strict signatures, all four
  Sparkle helpers, sandbox and XPC entitlements, and dSYM UUID parity; Sparkle
  `generate_appcast` EdDSA signing and 1-byte tamper rejection on the 36.1 MB `.zip` update
  archive were locally verified using an ephemeral fixture key (leaving Keychain unchanged).
- **Still awaiting live / signed acceptance:** Apple notarisation and live two-DMG Sparkle
  upgrade testing in a clean macOS user account or VM (needs a stored `notarytool` Keychain
  profile, owner-created Sparkle EdDSA key, and a private HTTPS test feed; GitHub Release
  `v0.7.0` predates `appcast.xml`), the remaining [spending guard checks](#secure-cloud-spending-guard), a live
  non-owner clean-account walkthrough, and owner sign-off on terms, privacy, licences and release.

### Secure Cloud spending guard

On 13 December 2026 a Secure Cloud training pod stopped itself at an already reached cap.
After the Mac verified all 57 files from two synthetic runs, a test client armed the AI Toolkit
agent (`eabce272`, captioning image) with the cap equal to estimated spend so far. The agent
used its pod-scoped credential, rejected a service-start probe with `409 watchdog_triggered`
and reported `budget_cap_reached`. RunPod independently showed `EXITED` more than 13 minutes
before the backup timer. The test client issued no stop request.

This checks an immediate stop after delivery. The [beta checks](BETA-PLAN.md#b4--guard-checks-in-the-gpu-acceptance-session-s)
still require crossing a future cap, idle shutdown and recovery after app quit, network loss
or sleep, discovery of an untracked rental and an idle extension. Both the training and
production images need those checks. On Community Cloud the Mac must stay available to stop the rental.

## Upgrade rehearsal (2026-12-28)

A test copy of 1.1 updated itself to a build of `main` through Sparkle's own window: check,
download, signature check, **Install and Relaunch**.

| | Source | Destination |
| --- | --- | --- |
| Code | `v1.1.0` (`c1b68054`) | `main` at `7fea2ea3` |
| Version | 1.1 (202612271524) | 1.1 (202612280014) |

- **Feed:** `http://localhost:8799/appcast.xml`, signed with a throwaway update key.
- **Signing:** both apps used `build-app.sh release --with-sparkle` with an Apple Development
  certificate and the hardened runtime. Neither was notarised.
- **Isolation:** the copies had their own bundle identifier, Keychain service and settings. The
  installed app, the public feed and the real update key were not touched.

**What survived.** City Lights was edited in the old build first: Arrival's chosen take changed to
take 3 and trimmed to frames 12–90. After the update, `production inspect` gave the same output for
City Lights and for a copy of a real five-scene film with 46 placed takes, and all 266 project files
kept their checksums. Both films reopened from **Open Recent**. Advanced user, Voice casting, daily
update checks and report sharing had all been moved off their defaults, and all four stayed put.
The installed app was the one in the feed, its signature verified, and a second check said it was up
to date. The new Help and **Blind A/B** were there.

**What failed.** Sending Studio a project folder with `open -a` while it is already running makes it
quit. Finder's **Open With** and a drop on the Dock icon use the same route, but were not tried.
Both builds do it, so the update is not the cause. macOS replaces the window when a folder arrives,
and Studio takes that for the last window closing. Quitting only when the user closes the window
kept Studio running in a trial, but the window stayed hidden, so 1.2 shipped with this open.

**Fixed on `main` after 1.2.** Studio now [takes the folder itself](../Sources/ConceptStudio/ProjectFolderEvents.swift)
once it is running, so macOS leaves the window alone. An isolated
test copy stayed open and showed the film for one folder after another, for a folder that launched
it, and with only Help open. Closing the last window still quit it. The folders were sent with
`open -a` in the background, not dragged from Finder.

### The first public update

The installed 1.1 (202612271524) found [1.2](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0)
(202612280040) on the public feed, installed it and relaunched. Both are Developer ID signed and
notarised, and the installed app is the published build. The visible settings, the recent films and
the saved RunPod key came through.

**Not covered.** Updating while a rental is running, and a paid take from the released 1.2.

## Private beta B1 — Developer ID updates (2026-12-09)

The opt-in Developer ID build (`build-app.sh release --with-sparkle`) uses Sparkle 2.10.1.
The app menu offers **Check for Updates…**. The standard Sparkle window presents release
notes and installation. Automatic checks start on and run daily while the app is open.
**Accounts & settings → App updates** controls the same preference Sparkle uses for
scheduling. Ordinary debug and unflagged release bundles omit the updater, its plist keys
and its entitlement. The marketing version still comes from `Version.txt`; a release
build's number is its UTC build time.

Sparkle requests an ordinary macOS quit on relaunch. The existing quit guard can keep
the app and rental running, or wait for a requested stop. With B2 reporting enabled, the
first launch of a higher installed build sends **Update installed** with numeric
`from_build` and `to_build` fields. This measures a build that actually ran, including a
manual upgrade. The first launch with reporting establishes the baseline. Same-build
restarts and downgrades produce no update event.
[Quit and retry in Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/blob/2.10.1/Documentation/Installation.md)

**Checked.** `scripts/tests/test-build-app.sh` built three real bundles with ad-hoc
signatures: the flagged release links Sparkle at its bundle-relative run path and its four
helpers, framework and app verify; the unflagged release and the debug build carry no
updater code, plist keys or extra entitlement; build numbers rose. The publishing tests ran
Sparkle's own `generate_appcast` and `sign_update` with a temporary key file: the archive's
signature verifies and altered bytes are rejected. Swift tests cover two cancelled quit
requests for one simulated rental and the update report across installed build numbers.
On screen, 2026-12-09, in a Developer ID signed flagged build: **Check for Updates…** sits
under About in the application menu, and Settings shows **App updates** with its daily-check
switch, which turned off and on. A manual check showed Sparkle's update error; no feed is
published yet, so the feed address answers 404. The first-launch sheet lists **Update
installed**.

**Not checked.** No update has been installed. Acceptance needs the owner's update key and
two notarised builds: install the older one from the disk image, publish the newer one,
check the feed and notes, cancel a relaunch with a rental, then install and reopen. Verify
Gatekeeper on the app and disk image, sandbox identity, recent project bookmarks and access
to existing Keychain items after the update.
[Release instructions](RUNNING.md#cut-a-beta-release-with-updates)

## Private beta B3 — terms, model licences and GPU spending (2026-12-09)

**Before you start** shows the terms summary, the existing sharing switch and the report
list. Continue records the bundled terms and privacy notice versions together. A reports-only
or terms-only record preserves the switch setting and shows the sheet once on upgrade. A change
to either document version brings the sheet back. Bump the changed document’s own header.
Reporting waits for Continue, including when a rental interrupts Quit and the person cancels. The full terms and privacy notice open offline from the sheet and Help.
Their source files live at the repository root. A SwiftPM build tool copies both and the
MIT licence they link into the app resource bundle. The reader keeps the privacy table's
two columns and opens links between bundled documents locally.

The training picker shows each H3 model's own licence notice and publisher link. The app
presents the notice before a first training rental or run for that model, including training
on an existing GPU. H3 reference building and starting a render pod each have their own
first-use notice. Switching a rented production GPU from training to its H3 renderer checks
the render notice before changing any running services. The model table controls which
notices need this treatment. The picker disclosures and publisher links remain available
after first use.

The Cloud GPU rental controls, H3 rate confirmation and Compute's Spend section describe the
limits as conveniences and identify RunPod's console as the record of what is running.
The budget and quit prompts, idle countdown and watchdog status distinguish a configured
limit, a request to stop and a stop confirmed by RunPod.

The local Swift 6.4 build included the tests. The focused run passed 75 tests in 15 suites,
including the B2 upgrade, terms version change, cancelled Quit, standalone bundle contents
and first-use notices. Strict SwiftLint passed. SwiftFormat reported 0 of 687 files needing
formatting. The full outside-sandbox suite, Swift 6.3.3 CI and the running-app walkthrough
are pending.

## Private beta B2 — usage and crash reports (worktree, 2026-12-09)

The app offers one sharing choice on first launch and in Settings. It starts on for the beta.
The sender requires both Continue and a valid build configuration. The Settings disclosure
reads the fields from the event definitions. Its history keeps the exact UTF-8 OTLP bodies
for the last 12 completed uploads, including a body for which the server returned an error.

Usage events cover app launch and quit, project kind, the nine training screens, caption
batches, rental starts and ends, training completion, render submission and completion,
scene export and typed operation failures. Call sites project custom models, GPU labels,
routes and errors onto known values or omit the field. No error description is passed to the
sender. Each report names the app (`service.name` `concept-studio-app` in the OTLP resource) and includes app version/build, macOS version, chip family, a resettable
install ID and a session ID. Resetting the install ID also rotates the current session ID.

The app marks a reporting session active and clears the flag on confirmed termination,
after the cloud-work quit guard. A clean quit saves one typed receipt. The next eligible
launch consumes it once with the original time, context, session and duration. This also
lets a first-ever launch omit the previous-exit field. A standalone POST at termination
reached a loopback receiver in 0 of 20 process exits, including ten with a warm connection.
Regular events use an ephemeral URLSession, a five-second resource timeout and no retry
or redirect. The app starts no process for reporting.

MetricKit crash and hang callbacks produce one log per accepted diagnostic. The entire
OS reporting interval must fall after the latest consent or ID reset. An interval that
began earlier is dropped unread. Each carries the version and build
that crashed or hung, as numbers, because macOS can deliver it after an update. Stack trees are reconstructed from typed
frame addresses, binary UUIDs, offsets and child frames. Formatted exception messages,
binary names and symbolic text have no field. The release script retains the matching
dSYM. See [building and symbolication](RUNNING.md#build-with-or-without-beta-reporting).

### Transport spike

Isolated arm64 SwiftPM executables sent one span to a loopback receiver. Both used Swift 6
language mode and Apple Swift 6.4 with four build jobs. Compilation measurements used
clean per-configuration outputs and warm system modules.

| Local measurement | Foundation OTLP/HTTP JSON | Official opentelemetry-swift 3.0.0 OTLP/HTTP exporter |
| --- | ---: | ---: |
| Extra remote packages | 0 | 3, including Swift Atomics 1.3.1 and SwiftProtobuf 1.43.0 |
| Extra package checkout size | 0 | 76 MiB |
| Cold dependency resolution | No extra dependencies | 63.90 s |
| Debug build after resolution | 4.03 s | 11.16 s |
| Release build after resolution | 6.47 s | 26.87 s |
| Release executable | 64,264 bytes | 11,243,544 bytes |
| Extra resource bundle | 0 | 1,524 bytes |

Direct OTLP/HTTP saves 11,180,804 bytes in these probe payloads. It also gives the
disclosure the bytes the sender submits and avoids the SDK batch exporter's failed-batch
queue. The app adds no package dependency. The figures estimate the effect on a cold CI job.
The hosted Swift 6.3.3 job and the size of a signed app DMG were not measured.

An official OpenTelemetry Collector 0.166.0 decoded a usage span and a crash log from the
app encoder. A loopback receiver verified the two paths, raw Authorization header,
content type, byte equality, single attempt on HTTP 503 and refusal to follow a redirect.
Both development-signed probe bundles passed signature verification and aborted before
reaching loopback within the nested sandbox.

**Live check, 2026-12-09.** A Developer ID signed, sandboxed release build of `1cd5f30`, run on
the desktop with sharing on, sent to the US Logfire project and each record was read back by
query: launch, a clean quit reported at the next launch with its session length and its own
time, and the next launch's clean or unclean previous exit. After a deliberate `SIGSEGV`,
macOS delivered the crash diagnostic about one second into the next launch, and it arrived
with signal 11 and the crashed version and build. Its ConceptStudio frames resolved against the
build's archived symbols to `ConceptStudioLaunch.main()`. Not exercised live: a hang
diagnostic, and a diagnostic delivered after an update. A crash record is sent at error
severity and a hang at warning.

**Quit on the first-launch sheet, 2026-12-09.** macOS refuses to quit while the sheet is up:
the Quit command did nothing and an outside quit request came back cancelled. The sheet now
has a Quit button. It closes the sheet and then asks the app to quit through the ordinary
path, so running work or a rental still gets its question in the window; if the app stays
open the sheet returns. Seen on screen in a sandboxed debug build: Quit ended the app, no
choice was stored, and the sheet came back at the next launch. A test covers a cancelled
quit with a rental running. Not checked on screen: that path, and ⌘Q on the sheet.
The Swift debug build including test targets and the SwiftPM release product both built.
The focused gate passed 59 tests across eight suites. It exercised actual demo and project
opens with sharing on, off and pending, the MetricKit callback with a formatted exception,
quit vetoes, interrupted training, and partial render recovery. Strict SwiftLint passed.
SwiftFormat reported 0 of 683 files requiring changes. A fixture frame from the release
binary resolved to a Swift function and source line using the dSYM staged beside the app.
The owner chooses the destination project and approves the token; the dashboard follows once data flows.

## Pod-side spending watchdog and native Apple Photos browser (v0.6.0), 2026-11-30

**Spending caps and idle stops now run directly on watchdog-capable cloud GPUs, custom training
container images are removed in favour of vetted GHCR images, and Apple Photos opens inside a
native album browser with optional on-device face matching.**

- **Pod-side spending-cap and idle watchdog (owner decisions T1, T2, T3):**
  - ConceptStudio detects `GET /health` `"watchdog": true` and `"watchdog_pod_key": bool`,
    decouples `/health` + watchdog arming/sync from `/services`/logs, reconciles `GET /watchdog`
    first (adopting tighter `min(local, remote)` caps/idle and remote `outputs_unsettled` holds),
    saves a tighter operator rental cap on tracked pods, and checks the pod ID, hourly rate, both caps, idle
    settings, custody hold and current stop authority before reporting offline protection.
  - **T1 (Pod-scoped key preference & Secure Cloud / vetted-image gating):** Prefers pod-scoped
    `RUNPOD_API_KEY` captured in agent memory at startup (`stop_credential_source = "pod_env"`,
    stripped from all child envs). Otherwise transmits the client RunPod key via `PUT /watchdog`
    **only** after live provider verification confirms ownership under the active key, **Secure
    Cloud**, and a vetted `ghcr.io/rationallyprime/concept-captioner-pod-*` image, over a
    no-redirect HTTP transport (`NoRedirectHTTPTransport` refusing 307/308 redirects). Community
    Cloud, unknown-cloud and non-vetted-image pods never receive a client key and arm for local
    service stop only while the Mac owns pod-level stop; Mac-side guards stay active as a fallback
    in all modes.
  - **T2 (Offline completion & disk custody):** When training finishes while ConceptStudio is
    closed or the Mac sleeps, the pod stops after its idle limit and preserves the trained model on
    the pod's disk/volume until reconnection; `AppLifetime` Close/Quit copy discloses this behavior
    with Stop remaining default. When the Mac is connected, it renews the idle hold for unsaved
    outputs. RunPod's terminal receipt is the matching pod in state `EXITED`. If the Mac missed
    the stop, the app reserves the possible additional GPU cost against the rental's cap. Reported
    GPU billing buckets narrow the estimate. A new allowance requires confirmation.
  - **T3 (Vetted GHCR images only):** Removed custom training container image UI and overrides
    (`podImage` default cleared); ConceptStudio exclusively uses its pre-built vetted GHCR images.
- **Native Apple Photos browser (`PHPhotoLibrary`, `c2` audit hardening):**
  - **Apple Photos…** on Images opens a native album browser covering Smart Albums (Recents,
    Favorites, Selfies, Videos, Screenshots), User Albums, nested folders and shared albums, with
    `All`/`Photos`/`Videos` filtering, batch selection, album provenance bound strictly to the
    loaded album snapshot (`Apple Photos · <Album>`), cached per-scan SFace reference embeddings
    with explicit scored vs. unavailable thumbnail accounting (**Match `<trigger>` faces**),
    cancellation-propagating off-main PhotoKit fetches, and generation-guarded state cleanup on
    album switch or sheet dismissal.
  - `app/ConceptStudio.entitlements` adds `com.apple.security.personal-information.photos-library`.
    The `.notDetermined` prompt discloses macOS `.readWrite` full library access explicitly (while
    describing thumbnail reads for browsing and face matching and full-size reads for selected imports).
    Verified macOS 15 public PhotoKit SDK boundary: `Photos.framework` exposes no `PHPerson`,
    `PHFace`, or People & Pets smart album, so Apple's out-of-process `PhotosPicker` (**Use system
    Photos picker (includes People search)**) stays one click away in the sheet header and
    permission states.

**Automated verification (`c0` full baseline + `c2` Wave 2 branch checks; full `c2` CI gate runs
against `candidate-v0.6.0-c2`):**

- **`candidate-v0.6.0-c0` full gate (`af6b70e`, base `95868a3` — 2,809 passing tests):**
  - Swift (`app` + `PrevisCore`, unfiltered): **1,272 passed** (0 failures) — `ConceptCoreTests`
    276, `ConceptStudioTests` 697, `ShotsMediaTests` 110, `PrevisCore` 189 (5 env-gated
    Blockout/timing tests skipped).
  - Python: `pod/agent` **883**, `pod/podctl` **129**, `pod/scripts` **412**, root Python **113**
    (3 skipped for optional `datasets`).
  - Pinned static checks (`mise exec`): SwiftLint 0.65.1 strict (`0 violations`), SwiftFormat
    0.64.1 lint (`0` issues), Ruff 0.17.2 check/format and ty 0.0.91 clean; live Swift ↔ Python
    `/watchdog` wire-contract round-trip passed with 0 mismatches.
- **`candidate-v0.6.0-c2` Wave 2 branch receipts prior to full `c2` CI gate:**
  - `swarm/pod-watchdog` (`441d4f3`): `pod/agent` **892 passed**, `pod/podctl` **138 passed**,
    Ruff 0.17.2 + ty 0.0.91 clean.
  - `swarm/apple-photos` (`fd0f51f`): **55 targeted Swift tests** passed across 7 suites,
    SwiftLint 0.65.1 strict + SwiftFormat 0.64.1 clean.
  - `swarm/mac-watchdog` (`cf5e783`): **203 targeted Swift tests** passed across 29 suites
    (including 3/3 clean runs of `PodWatchdogTests|PodWatchdogAuditTests`), SwiftLint 0.65.1 strict
    + SwiftFormat 0.64.1 clean.
  - Signed/sandboxed debug bundle (`scripts/build-app.sh debug`): signed with Apple Development,
    verified with `codesign --verify --strict --verbose=2`, with both
    `com.apple.security.app-sandbox` and `com.apple.security.personal-information.photos-library`
    confirmed embedded.

**Evidence at v0.6.0.** These were automated source, wire-contract and signed-bundle checks.
See the [later live spending guard result](#secure-cloud-spending-guard). Live `PHPhotoLibrary`
permission prompts, iCloud asset downloads and desktop interaction still await a walkthrough
on the signed build.

## Trainer choice, portable comparisons and full-size media, 2026-10-25

**Choose a trainer for Krea 2, inspect images and clips at full size, and generate comparisons
from a published or Mac-saved LoRA on a new GPU.** The app and pod read the same version 2
model table. Each model appears once; a trainer choice appears when the model has several.
Saved runs still resolve their recorded model and trainer, and the 25 earlier pairings retain
their settings.

Krea 2 keeps musubi-tuner as its default. Its second pairing uses AI Toolkit with regularisation
on at weight 1.0, rank 32, AdamW at a constant 1e-4, 1024 px and no caption dropout. Class images
come from Krea 2 Raw. Training samples and base/LoRA comparisons use Krea 2 Turbo at 8 steps
without CFG. The AI Toolkit pairing remains **unverified** until the owner's in-app comparison;
both trainers remain available.

The media overlay opens from a thumbnail or Space, navigates with arrows and closes with Esc.
It plays clips and shows resolution, size, recorded source, caption, mapping, face score,
warnings and training inclusion. Captions can be edited there. Report renders use the same
viewer. Newly imported media records its source; older items without that history say it was
not recorded. New project repository names transliterate Unicode letters, and new projects
start with a caption provider connected in Settings.

Every new pod exposes `22/tcp`. To enable key-only SSH, turn on **Advanced user** in Settings,
open **Advanced: custom servers and training images**, enter an **SSH public key**, then
**Save preferences** before creating the pod. The images start SSH only when a key is supplied;
without one, the agent starts as before. The server includes `rsync` and SFTP for file transfer.

Verification: 493 app tests, 276 core tests, 823 agent tests and 406 script tests passed, along
with the pinned formatting, lint and affected type checks. Independent review covered the
implementation and repairs. A native synthetic-media walkthrough verified image and clip
opening, playback, navigation, caption saving and the overlay layout. Real CPU containers
verify key-only SSH and bidirectional `rsync`; the
[image release receipts](../../pod/images/README.md) record the exact variants and checks.
ConceptStudio 0.4.1 and its DMG are Developer ID signed, notarised and stapled.

The owner will perform the live Krea training, publication/report, fresh-GPU comparison and
RunPod-to-Mac checkpoint transfer. The preparatory acceptance check stopped before renting a
GPU, and no existing pod was changed. The CPU and source checks above do not establish Krea
training quality or completed GPU acceptance.

## Hugging Face browser sign-in, 2026-10-24

**Connect Hugging Face, publish your dataset and save your trained model without copying a token.**
Sign-in is available in Settings, Publish and Training. The account grants repository publication
and access to approved gated models; credentials are saved in Keychain. Pasted tokens remain
under Advanced, with an explicit switch between the two connection methods.

A fresh browser connection completed the workflow in the signed native app: three synthetic
images were published as a private dataset, the gated FLUX.1-dev weights downloaded on a
Secure Cloud RTX 5090, and one 512 px training step completed. The app then published the
LoRA privately using the current credential. Reopening the app retained the connection and
the project's published dataset revision.

The **171,969,360-byte checkpoint** and all eight published files were downloaded from the
exact private model revision and verified against Hub sizes and hashes. The checkpoint's
SHA-256 is `17d77a46b5a8a07daad031bab1e71c011ee95a3d9717b825962299e94f601d04`.
The saved native parameters and published run metadata record `push_on_finish: false` and
contain no transient Hub token: the Mac initiated publication after the trainer finished.
The test GPU was verified stopped and removed after output custody was established; its two
task secrets were removed, and unrelated pods and secrets were preserved.

The live training used `aitoolkit:v0.3.14-20261024`. Each credentialed action checks the running
service's support before uploading inputs or changing services, then obtains a current token
at launch. Refresh credentials stay on the Mac. [RUNNING.md](RUNNING.md) describes renewal,
local disconnection and result recovery.

## Installed GPU services, 2026-10-24

**The app offers the tools installed on the running GPU.** Training, Resume, generation,
Upscale, reports, cleanup and TensorBoard use the agent's actual service inventory. Each action
refreshes its required services before preparing inputs or starting work. A missing retained
caption server is included in that check. The recovery message identifies the image or rental
choice needed for the task.

A missing TensorBoard installation does not block training. If the image cannot publish a
LoRA, the app collects the verified checkpoint into the project. The
[image release ledger](../../pod/images/README.md) records each published image's exact installed
service set and the refusal checks for unavailable services.

## Friction fixes, 2026-10-22

Implemented named project creation and Hub URL/subfolder import, recursive folder import,
duplicate exclusion, fixed-bottom Cloud GPU access, kept stopped GPUs, purpose-specific GPU
selection, startup/rental progress, activity-aware idle stops, typed idle intervals and
workspace-scoped storage reporting. Added bulk Mapping, Not sure notes and filtering,
forward-only confirmation, reference selection from thumbnails, resumable contact-sheet
requests, bounded self-hosted concurrency and per-image retries. Removed the general-image
fingerprint reference-match button.

Adult content is a shared Python/Swift job setting. Person defaults describe dress or undress;
adult jobs additionally describe sexual activity and other people. Publish locks privacy on
for those jobs and verifies the actual destination before upload. Hub publication and direct
GPU upload omit uncaptioned media by default, with an explicit override, and always omit
excluded and Not sure samples. Publication uses saved captions from disk.

Verification completed:

- Full Swift run: 352 app tests and 267 core tests passed. Focused import/project and Mapping
  checks were repeated after the final native-dialog and benchmark-default changes.
- Python package tests, Ruff and type checks passed; affected pod storage tests passed (9).
- Native app walkthrough used synthetic fixtures: named Save panel, nested import, actual
  byte-identical duplicate detection and exclusion, adult policy, single-face confirmation,
  Not sure notes, publication omissions and private toggle.
- A development-signed sandboxed build verified existing-project opening, unrelated-folder
  refusal and remembered Save-panel location. Existing folders use a native Open confirmation
  to grant directory access instead of a destructive-sounding Replace prompt.
- Actual SwiftUI renders covered Mapping, suggested assignments, Concepts and Publish at
  minimum/default sizes in both appearances. A truncated confirmation action was repaired.
- Independent code review covered import, Mapping, GPU lifecycle and shared publishing policy;
  material findings were repaired and independently checked.
- Live ChatGPT Mapping trials and the locator cross-check selected 3×3 contact sheets. See
  [measurement and anonymous receipts](MAPPING-BENCHMARK.md). Source mappings were preserved.

PR #32 merged at `03d5e5d` after all seven CI checks passed. The cancellation-test crash was
reproduced and fixed; review repairs covered Not sure state across target replacement, stale
kept-pod records, private adult training outputs, and custom-skill import into existing folders.
The hosted Mapping measurements are recorded in [the benchmark](MAPPING-BENCHMARK.md).

**32 GB Blackwell captioning passed on an RTX PRO 4500**, using the exact
`RationallyPrime/CapQwen3.6-27B-BLIP3o-Long-Caption-Distilled-FP8-NVFP4` checkpoint and the
`v0.3.8-20261021-captioning` image. Nine photos spanning three confirmed assignment combinations
went through the native app's captioning action. Eight captions were saved; one response
marked a partly visible assigned subject unusable. The native publication action uploaded the
eight captioned samples to a private dataset and read back the matching metadata and revision.
The test used copies; the confirmed source project stayed intact. No family names or images
are included in this repository.

The first synthetic-image request took 122 seconds while the runtime warmed. A separate batch
of four concurrent requests on the same synthetic image took 22.3 seconds. Across the full
native-action run, observed memory peaked at 28,554 MiB of 32,623 MiB. The GPU ran for 26.7
minutes and was verified stopped; estimated compute and running storage cost was $0.33.
These are capacity and functional measurements, not a caption-quality ranking. Following this
run, the owner selected this checkpoint as the default self-hosted captioner with a **32 GB**
caption GPU minimum. Explicit custom model and memory choices remain intact.

After macOS Keychain approval, the native window reopened the saved project, showed eight
captioned samples selected and the uncaptioned sample excluded, and published successfully
with **Private dataset** on. A fresh Hub read verified the private destination and all eight
captioned metadata rows. Both the native actions and the window publication used real services.

## Local Mapping, photo preparation and training reports, 2026-10-22

**SFace matches identities on the Mac.** The app downloads the licensed weights on first use,
aligns faces with Vision, presents Match / Needs review / No match bands, warns about small or
blurry references, and bulk-confirms only confident single faces. The native pass over 69
confirmed-copy photos had no processing failures and no false Match-band assignments across
60 confirmed-absent concept cases. Reference-dependent misses remain visible in the
[anonymous benchmark](MAPPING-BENCHMARK.md).

**Photo preparation keeps the originals.** Tone, colour, auto-enhance, drag crops, rotation,
straightening and face-assisted crop suggestions work locally. Outlier correction applies an
individual adjustment to each selected photo. Supported loss masks exclude unwanted regions
from training; on-the-fly augmentation respects trainer support, image shape and captioned sides.

**Training reports compare matched renders against frozen prompts, seeds and reference bytes.**
Prompts use attributes absent from the project's captions; adult projects use manually written
prompts. Identity and bleed use SFace, style uses VGG19 features, and the GPU captioner scores
prompt adherence. Resuming a run refreshes its report against the new checkpoint while keeping
prior renders in Generation history. Report judging preserves the user's caption-model choice.
The [running guide](RUNNING.md#try-a-trained-result-and-reuse-a-run) explains report controls and score meanings.

## Recent completed work, 2026-10-21–22

**A complete 267-image captioning project.** The owner's 2026-10-22 briefing records taking a
single-person dataset through ConceptStudio **0.3.1** the previous night: Hub import, concept
definition, mapping, captioning on a rented GPU and private dataset publication. The resulting
improvements are in [PR #32](https://github.com/RationallyPrime/concept-studio/pull/32).

**H3 adapter comparison.** The 2026-10-21 experiment trained both adapters for **3,000 steps** on
the same **33-image dataset**, with rank 16, learning rate 1e-4, 768/1024 buckets and seed 42.
On an RTX PRO 6000 with the **v0.3.7-20261021** image, Ostris v3 took about **21 minutes** and
Circlestone about **26 minutes**. Matched base/LoRA images used checkpoints 1200, 2100 and 3000,
seeds 42 and 43, **1024 × 1024**, **28 inference steps** and **guidance 1.0**. Downloaded renders
passed SHA-256 checks; checkpoints were published privately and the GPU was stopped.

Both arms peaked near step 2100, with mean ArcFace similarity **0.371 and 0.366**, respectively,
for Circlestone and Ostris over six trigger-prompt faces per checkpoint. Visual review favoured
Circlestone for natural rendering and the no-trigger control; Ostris trained about 20% faster.
The comparison retained Circlestone as the stills default. Both arms also produced occasional
white side bars, recorded for follow-up. This comparison used one subject and two render seeds.

## Walkthrough integration, 2026-10-12

The walkthrough delivered account setup, project import, caption review and GPU controls in one
coherent flow. Settings separates captioning connections from publishing and training accounts.
Connection checks validate saved keys; Captioning tests the selected model. Provider catalogs
follow the account and server in use. Imports preserve captions and response records through
renaming and normalization. Mapping supports bulk acceptance of proposals with Undo.

Help bundles the supplied **177-entry glossary, two readings and 81 sources**, plus **18
operational entries**. Search, aliases, related terms and contextual definitions connect it to
every workflow screen. Welcome provides orientation; Images holds the full training explanation.

GPU selection follows storage location. Stop preserves persistent pod disks; Remove deletes them.
Output-custody guards protect unsettled results, including runs with lost start acknowledgements.
H3 controls expose checkpoint cadence, retention, precision, buckets and the training adapter.

The integration gate passed **550 Swift tests** (289 app, 261 Core), **118 Python reference tests**
and **315 pod-script tests**, with clean SwiftLint, SwiftFormat and Ruff checks. Independent
review accepted the project, provider and UI changes and closed startup/output-custody defects.
The [repair record](../../docs/process/walkthrough-repairs-2026-10-12.md) covers the seven
hardening lanes and follow-up `cd5f746`. Developer ID signing followed on 2026-10-14.

## Model table

One [model table](../Sources/ConceptStudio/Resources/Training/model-table.json) supplies the app
and pod images with model choices, recipes, GPU requirements, checkpoints, resolutions, video
rules, caption profiles and saved-run capabilities. Model-specific hooks handle H3 recipes,
LTX buckets and generation. See [the model-table guide](../../docs/model-table.md) for the schema
and extension points.

The seven `verified` rows are **FLUX.1-dev, LTX-2.3, LTX-2.5, MiniMax H3, Z-Image,
Qwen-Image-2.1 and Krea 2** (on musubi-tuner). Nineteen additional models have `unverified`
default recipes (plus Krea 2's second pairing on AI Toolkit, for 20 unverified pairings across
26 models / 27 pairings total), exposing pinned AI Toolkit defaults for architectures including
MiniMax H3 Image, FLUX.2, FLUX.2 klein, Chroma, SDXL, Lumina 2 and HiDream-O1. Advanced user
shows these as **Unverified recipe**, with their licences, GPU requirements and training notices.

LTX-2.3 and LTX-2.5 replaced LTX-2 on 2026-10-15. Both completed 100 steps at 512 on a 32 GB RTX
5090 with the v0.3.4 LTX image: **5.0 and 5.8 minutes, 27.6 GB peak**, followed by matched
base/LoRA clips through `generate-ltx`. LTX-2.5 used the split-pack path and requires gated Hub
access. Z-Image and Qwen-Image-2.1 present training length in epochs and send steps to the trainer;
both compare through `aitoolkit_arch_image`. Z-Image's picker documents use on Z-Image-Turbo at
about twice the strength. Qwen-Image-2.1 requires a GPU with at least 80 GB.

## Advanced user switch

**Settings → Advanced user** opens custom captioning servers and key-only SSH, model and batch
controls, multiple concepts, caption overrides, starting-model selection and detailed training
settings. The switch starts off and is remembered per install. Hiding advanced controls preserves
their values; each screen identifies active non-default settings and where to edit them.

## Regularisation images and REPA

**Regularisation images** offers generated class sets for FLUX.1-dev, Z-Image,
Qwen-Image-2.1, H3 and Krea 2 (AI Toolkit). Nineteen additional AI Toolkit rows accept an existing class-image folder.
Both LTX rows and Krea 2's musubi route explain that their pinned trainer lacks native prior
preservation. The [per-row table](../../docs/model-table.md#regularisation-coverage) records the
mode and reason for all 27 model/trainer pairings (26 models). Advanced controls expose the folder choice and regularisation
strength; the app captions supplied images through the project's captioner.

H3 defaults to 16 reusable class stills; the three image-model defaults use 40. The app shows
image counts, class nouns and preparation work before training. Qwen-Image-2.1 also offers
**Representation alignment (experimental)**. Regularisation alternates subject and class
examples, adding training work to preserve the base model's range.

The app draws regularisation images with the base model, then uses the project's captioner,
skill and profile to describe them by class noun, without identity triggers. On one GPU it
switches between drawing and captioning services. Saved runs capture the generation settings,
captions and all six REPA settings so Repeat restores the original configuration. Epoch/step
conversion accounts for alternating training and regularisation examples.

The [model-table guide](../../docs/model-table.md) describes eligibility and configuration;
bundled Help explains regularisation, prior preservation and representation alignment. The
[2026-10-14 run](#end-to-end-run-through-the-app-2026-10-14) exercised both aids through the app.

The **2026-10-22 H3 acceptance run** generated and captioned all 16 class stills, trained six
steps with native prior preservation, saved a hash-verified checkpoint and completed its
automatic two-prompt report. Four matched renders received real GPU prompt-adherence scores;
SFace recorded identity scores and explicit missing-face coverage. The same renders exercised
the pretrained VGG19 style component. End-to-end time was 14 minutes 31 seconds on a 96 GB
Blackwell. [GPU status](../../pod/docs/POD-STATUS.md#h3-regularisation-and-automatic-report--2026-10-22)
records the exact scope, measurements and resource cleanup.

## Upscale and restore with SeedVR2, 2026-10-22

**Upscale and restore…** selects images and clips from Images, recommends samples below the
training resolution, and offers SeedVR2 3B or 7B. The sheet shows the GPU price, weight-download
size, model licence and restoration guidance. Results appear beside their originals for review.
**Keep**, **Discard** and **Put back original** manage each result, including after project reopen.

The app uploads media under neutral names, starts `upscale-media`, displays completed-item
progress and verifies downloaded SHA-256 hashes. Keep preserves the locator mapping and retains
the original caption with the original media. The GPU stays active throughout processing.

The **published v0.3.10 images run SeedVR2 on the trainer's PyTorch 2.13**. Its compressed
environment and source layer shrank from 2.96 GB to 202 MB. All seven images passed authenticated
CPU controls; all three trainer stacks passed SeedVR2 import and command-line checks. A real
32 GB Blackwell and a 96 GB Blackwell each completed first-use weight download, a 1024 × 1024
image and a 21-frame clip with verified audio and output hashes. Automated tests cover keep, discard, persistent revert,
name collisions and the app's GPU flow; light/dark renders cover selection and review.
[GPU status](../../pod/docs/POD-STATUS.md), [published images](../../pod/images/README.md) and
[the service contract](../../pod/docs/POD-SPEC.md) carry the runtime results and implementation details.

## Implemented

- **Prepare training examples.** Import images and clips from files, folders, Photos or Hub
  imagefolder datasets. Review duplicate groups, include/exclude examples, crop images, normalize
  HEIC/TIFF and approve exact video segments. Undo restores curation changes. Publication removes
  previously published excluded targets and preserves unrelated remote files.
- **Define the concept.** Start with one person, object, character, style or movement. Style and
  motion map to the whole target; locator concepts use confirmed subject assignments. Advanced
  settings add concepts and caption-policy overrides.
- **Work with exact clips.** Playback and frame inspection support approved constant-rate segments
  with aspect-preserving, 32-aligned dimensions. LTX uses `8n+1` frames; H3 uses `17n+5` at 24 fps.
  LTX derives its preprocessing buckets from those targets. The editor identifies variable-rate
  selections that need a constant-rate portion. Provider support is listed in [Core status](CORE-STATUS.md).
- **Caption and review.** Choose a provider, review captions beside the media and protect final
  captions. ChatGPT streams real text into the per-sample preview; completed validated captions
  are saved. Imports preserve existing captions and human-final records.
- **Publish or upload directly.** Hub publication carries included targets, saved captions,
  records, metadata and the shared job. Without a Hub token, Start training sends an immutable
  snapshot directly to the agent: up to 2 GiB per file and 20 GiB per dataset. Resume checks the
  exact input digest; Repeat accepts edited inputs as a new run. The direct route is included
  in v0.2.2 and later images.
- **Save, repeat and resume runs.** Project history records dataset revisions or input digests,
  settings, checkpoints, outputs and available GPU cost data. Run budgets begin before input
  preparation; Resume retains the cap and accumulates continuation cost alongside the computer cap.
- **Compare and retrieve results.** Supported model routes generate base/LoRA pairs with matched
  prompts, seeds and selected checkpoints. Downloads verify each manifest-listed file and retain
  partial outputs for recovery. Models and comparison galleries can be saved to the Mac.
- **Connect accounts.** ChatGPT sign-in and OpenRouter browser authorization have separate account
  flows. OpenRouter uses PKCE and a loopback callback; credentials are stored in Keychain. Manual
  provider keys remain available.
- **Manage projects and storage.** Recent projects retain recoverable entries after access failures.
  Storage controls report usage and clean completed datasets while retaining active inputs and the
  last three resumable datasets. A pruned Hub dataset is restored from its saved exact revision.
- **Control GPU cost and output custody.** Watchdog-capable Secure Cloud pods enforce spending
  caps and idle stops directly on the pod (using an in-memory RunPod key, never in pod env or
  disk); Community Cloud pods arm local service shutdown only while the Mac enforces pod-level
  stops, and Mac-side guards, startup reconciliation and pending-output checks stay active as a
  fallback across all modes. RunPod secrets deliver Hub and agent credentials to the pod through
  secret references. Project-contained skills and CLI-compatible job/sidecar formats keep work
  portable.

## Exercised in the native window

**2026-10-11 offline demo:** a native walkthrough covered Welcome, all nine journey screens,
Settings, Advanced controls, File/Go menus and scrolling. It exercised synthetic-photo import,
Exclude/Undo, crop preview, prepared mapping and captions, Final/Save protection, simulated
publication and rental, training completion, saved settings, Repeat and Stop. The walkthrough
caught and repaired paragraph width and concept-sheet state; custom style details survived reopen
and an unchanged Save.

**Clarity and repair checks:** Concepts ⌘↩ opened Mapping for Person and Captioning for Style/Motion.
The crop preview showed all four edges and dimmed excluded pixels. Reference comparison displayed
agreement or no confident suggestion alongside human mappings. Caption edits showed the unsaved
notice without moving the image. Recent entries displayed parent folders and removal controls.
Monitor distinguished **Training: Finished** from **Computer: Running** in the simulated run.
The expanded Concepts controls, **Demo · no charges** badge, simulated storage cleanup and Stop
were inspected in the rebuilt window.

Keyboard controls and downloaded media passed the
[unlocked-Mac checks](#unlocked-mac-follow-up-2026-10-11).

## Offline verification

| Gate | Passing checks |
| --- | --- |
| v0.6.0 watchdog & Apple Photos (`af6b70e`), 2026-11-30 | 1,272 Swift (276 Core, 697 Studio, 110 ShotsMedia, 189 PrevisCore); 883 agent, 129 podctl, 412 pod scripts, 113 root Python (2,809 total); SwiftLint 0.65.1 strict, SwiftFormat 0.64.1, Ruff 0.17.2, ty 0.0.91 clean; live Swift↔Python `/watchdog` round-trip; signed/sandboxed debug bundle verified |
| Local Mapping, photo controls and reports, 2026-10-22 | 399 app + 267 core Swift tests; 753 agent + 375 pod-script tests; strict lint, format and type checks; native signed packaging and four-size/appearance UI renders |
| Walkthrough/glossary integration, 2026-10-12 | 550 Swift: 289 app + 261 Core; 118 Python reference; 315 pod scripts |
| Walkthrough/H3/help, 2026-10-11 | 498 Swift: 238 app in 39 suites + 260 Core in 38 suites; 117 Python reference |
| Walkthrough clarity, 2026-10-11 | 478 Swift: 218 app + 260 Core; clean Swift formatting across 153 files |
| Review repairs, 2026-10-11 | 450 Swift: 190 app in 29 suites + 260 Core in 38 suites; 116 Python; 660 agent; 291 pod scripts; 125 podctl |
| Overnight implementation | 402 Swift: 160 app + 242 Core; 94 Python; subsequent dataset-switch repair: 23 session/history tests |

SwiftLint, SwiftFormat and Python Ruff/format passed the respective gates. The review-repair and
overnight formatter passes covered 145 and 129 Swift files, each with two resource exclusions.
Debug builds and independent reviews passed across the six repair threads, upload flow and
dataset-switch fix.

Coverage includes authorization and cancellation; seven concept categories; exact media and
sidecars; curation and Undo; Hub file selection; immutable direct upload, quotas and digest
checks; generation requests; run restore/repeat/resume; budgets and output custody. Synthetic
H3 fixtures export **22- and 39-frame audiovisual segments**. Video tests check variable timing,
visible edges, HEIC/TIFF normalization and restoration. Actual URLSession SSE reaches the runner
before sidecar creation and clears correctly on retry, failure and cancellation.

The offscreen harness rendered **116 light/dark, minimum/default states**, including Help at
**640 × 480 and 780 × 720**, with clean lint/format across **164 Swift files** at the earlier
presentation gate. Review covered all nine screens, Welcome, Settings and Help; focused rerenders
checked Captioning width and video-editor start/duration controls. Expanded Advanced controls,
keyboard interaction and native vibrancy were checked separately in the native window.

<a id="live-evidence-and-remaining-acceptance"></a>

## Live runs and follow-up checks

On 2026-10-10, lab commit `e620882` completed private Hub upload/download, Gemini and vLLM image
captioning, native RunPod status/stop and FLUX/LTX event reads.

| Run or connection | Recorded result |
| --- | --- |
| Gemini native video, 2026-10-11 | Exact approved synthetic MP4: 9 frames, 512 × 288. `gemini-3.8-flash` returned HTTP 200 and a usable Caption; 4,389 input / 76 output tokens. Explicit 24 FPS sampling resolved the default-sampling 400, checked with a single-variable control and the production client. |
| FLUX generation and Resume, r1 image | Matched 256 × 256 base/LoRA PNGs, seed 42, four inference steps; downloaded files and manifest matched their hashes. Resume advanced the synthetic run from step 2 to step 3 and saved a distinct checkpoint with step-3 metadata. |
| LTX video, r2 image | Preprocessed the approved 512 × 288 × 9 clip, trained two steps and resumed to step 3. Matched videos each decoded to 49 frames at 512 × 512, 24 fps; the complete manifest recorded the step-3 checkpoint hash. |
| Native retrieval and reopen | FLUX and LTX models/comparisons downloaded through the app and reopened offline. The FLUX import restored one run and one comparison. |
| TensorBoard access | Session/cookie handshake passed through the real RunPod proxy, including unauthenticated and out-of-scope rejection. |
| ChatGPT and OpenRouter, 2026-10-11 | Owner confirmed native sign-in and live image captioning with both providers. |

Both FLUX/LTX runs used **one 32 GB GPU and 62 GB host RAM**. After output retrieval, independent
status reads confirmed both GPUs **Exited**. FLUX ran on r1, followed by source/hash and CPU checks
of the checkpoint-snapshot repair; LTX ran on final r2. The LTX input hash matched at native export
and exact-revision Hub download.

The Gemini results, including all three requests, are in
`evidence/2026-10-11-video-native-proof/README.md`.
[Published images](../../pod/images/README.md) lists release commits, digests and build history.

## End-to-end run through the app, 2026-10-14

A **Developer ID-signed, notarised and stapled release build** completed the first full training
run through the app's interface with a real single-person image dataset. macOS requested Keychain
access once per stored key on first use.

| Stage | Result |
| --- | --- |
| Publish | Dataset published to a private Hub repository. |
| Rent | One RTX PRO 6000, 96 GB, with a persistent pod disk and `v0.3.3-20261014` AI Toolkit image. |
| Regularisation | 40 base-model images generated and captioned without the identity trigger. |
| Train | Qwen-Image-2.1, 10,004 steps, regularisation and REPA: DINOv2 giant, block 8, weight 0.5. Checkpoints every 500 steps; elapsed time 1 h 19 min. |
| Deliver | Final LoRA pushed to a private Hub model repository. Intermediate checkpoints retained on the pod disk and copied separately. |
| Record | Saved runs captured model, dataset, settings, destination and US$3.99 GPU cost against a US$10 run budget. |
| Stop | Automatic idle stop ended GPU billing. |

The run drove five fixes: removal of an absent computer under the current key (#16), project-owned
training destinations, publication guidance and upload activity tracking, clearing stale 404 event
status, and a labelled run budget (PR #17).

## Next checks

- Extend current-image live coverage for storage cleanup and same-run Resume; SeedVR2 on
  32/96 GB and H3 direct upload, regularisation and automatic generation/reporting passed.
- Reconcile H3 clip training/generation, external warm-start and same-run Resume follow-ups with
  the latest runs; add a clip-adapter comparison alongside the completed still-image experiment.
- Record native TensorBoard rendering during a live run.
- Record human VoiceOver navigation and signed-build Photos/bookmark behavior across rebuilds.
- Verify the [current build and upgrade path](#distribution--beta-readiness-snapshot-2026-12-13) before publishing a new installer.

**Operating requirements:** Secure Cloud GPUs running a watchdog-capable pod image enforce
spending caps and idle stops on the pod even if the Mac sleeps; keep ConceptStudio running and the
Mac awake for Community Cloud GPUs and older pod images (and as a fallback). Startup reconciliation
resumes these guards. Stopped GPU storage continues to accrue storage charges.
[RUNNING.md](RUNNING.md) covers account, cost and storage operation.

## Unlocked-Mac follow-up, 2026-10-11

Native synthetic-clip import and playback passed. A selected segment starting at frame 19 exported
as **17 frames, 30 fps, 512 × 288**; Undo restored the original hash. A zero-tolerance seek repair
made the selected first and late frames display correctly. Tab reached glossary terms; Space and
Return opened their popovers and Escape closed them. All three keys passed in the rebuilt window.

The retained FLUX comparison displayed two labelled images, with working gallery/model Reveal
links in Finder. The retained LTX pair reopened in native video players and played successfully.
Command-number navigation and Go Back passed. OpenRouter opened browser authorization and
cancelled cleanly; ChatGPT reached two-factor authentication and cancelled cleanly. The owner
subsequently completed both sign-in and live-captioning paths.

Recent-project restoration passed across restarts of the same preview build. An ad hoc rebuild
exposed a bookmark-access failure; the repair retained the Recent entry and requested folder
reselection. Native readback confirmed both behaviors. The repairs passed **25 focused Swift
tests**, lint/format and independent review.

<a id="h3-source-integration-and-remaining-runtime-proof"></a>

### H3 training and generation

The H3 route uses pinned AI Toolkit `minimax_h3`, BF16 component downloads, exact approved clip
groups and imported native recipes. New runs can initialize from external LoRA weights with fresh
counters and optimizer state. Same-run Resume retains its separate continuation path. Comparisons
capture the native network recipe and selected weights for matched base/LoRA prompts and seeds;
still-trained adapters support still or video generation.

The app applies a **96 GB GPU requirement** for the reference recipe. Metadata checks accepted
**18 prepared clips** with exact decoded frame counts, **24 fps**, **32-aligned dimensions** and
a **1024 resolution cap**. Export, initializer, generation and budget checks passed offline.
The v0.2.3 release powered the still-image run below. The later adapter comparison exercised
matched image generation on v0.3.7.

## Owner/Claude H3 run, recorded 2026-10-12

The [walkthrough record](../../docs/process/walkthrough-2026-10-11.md) reports **3,000 training
steps on 69 still images**, with Gemini captions, the clean **v0.2.3 AI Toolkit image** and a
**96 GB RTX PRO 6000**. The **179 MB LoRA** was published privately and the GPU stopped after
approximately **72 minutes**, at an estimated **US$3 GPU cost**.

## ChatGPT connection follow-up, 2026-10-11

The rebuilt ChatGPT client handles raw-byte SSE framing (`60469b4`) and captions delivered through
`response.output_item.done` before a successful completion with `output: []`. It retains indexed
completed items, requires `response.completed`, preserves a populated final output and rejects
failed, incomplete, interrupted or refused responses.

Settings prepares the selected account's model catalog within its cancellable connection test,
so a fresh launch can test the account immediately. Native Settings confirmed ChatGPT plan access
and the OpenRouter credential in Keychain; Gemini's key was installed separately.

A live request through the rebuilt **`ChatGPTModelClient`** sent one synthetic demo PNG and
received **HTTP 200** with a usable Caption from **`gpt-6.1-sol`**, using **2,067 input / 49 output
tokens**. The owner then confirmed the native connection test and live captioning. Focused gates
passed **19 Core stream test methods** and **23 app account test methods**, with independent
source acceptance. Developer ID signing and notarisation followed on 2026-10-14.
