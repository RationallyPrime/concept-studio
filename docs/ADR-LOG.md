# Architecture decision log

This log preserves accepted owner decisions independently of implementation progress and
rewrites of the product brief. **Implemented does not mean superseded.** Keep accepted decision
text and its date. Change a decision only on the owner's instruction: add a dated superseding
record, link both records, and retain the original text. Correct factual implementation notes
separately; an implementation gap does not weaken the decision.

## Provenance and reading order

ADR-0001–ADR-0005 were accepted on **2026-10-11**. Their decision text is restored verbatim from
[the app brief before the overnight rewrite](https://github.com/RationallyPrime/concept-captioner/blob/36617c8/app/docs/APP-BRIEF.md).
The rewrite in [8c86061](https://github.com/RationallyPrime/concept-captioner/commit/8c86061dce1ca3b46dfc8d276c24c9d9053cdfad)
removed the explicit records; it did not supersede the decisions. The owner reaffirmed their
retention on the same date and asked for this durable log.

[Product](../app/PRODUCT.md) describes the current audience and [the shared instructions](../AGENTS.md)
apply to contributors. For original approvals consult the dated decisions below and
[the October record](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/docs/process/overnight-review-2026-10-11.md#owner-decisions-on-the-items-above-2026-10-11-afternoon).

Implementation notes below are a source/evidence snapshot at `d184557` on 2026-10-11, not new
decisions or a claim that every requirement has passed a live user walkthrough. Dated follow-ups
record repairs without erasing that snapshot or changing the accepted decision text.

| Record | Decision | Decision status |
| --- | --- | --- |
| [ADR-0001](#adr-0001--project-files-and-custom-skills) | CLI-compatible project files and project-contained skills | Accepted |
| [ADR-0002](#adr-0002--chatgpt-plan-access-and-streaming) | ChatGPT plan captioning without a silent billing change | Accepted |
| [ADR-0003](#adr-0003--money-safety-and-running-computers) | Price, budget, idle, quit, stop, wake and reconciliation controls | Accepted |
| [ADR-0004](#adr-0004--delivery-of-the-trained-lora) | Private publication or local delivery, with result preservation | Accepted |
| [ADR-0005](#adr-0005--sandbox-compatibility-and-callback-lifetime) | Sandbox-compatible architecture and bounded sign-in listeners | Accepted |
| [ADR-0006](#adr-0006--production-platform-projects-scenes-cast--world-and-one-compute) | Production projects, reusable assets and shared Compute | Accepted |
| [ADR-0007](#adr-0007--sharing-the-app-licences-the-spending-guard-and-telemetry) | H3 licence handled by a second render model and the terms; the spending guard is a convenience; anonymous telemetry to Logfire | Accepted |
| [ADR-0008](#adr-0008--retiring-the-python-captioner-and-hex-filename-reference-recovery) | Retire the Python captioner and hex-filename reference recovery; default `HubFolderSink` to private | Accepted |
| [ADR-0009](#adr-0009--pods-for-adapter-training-serverless-for-everything-else) | Rent pods for adapter training; send everything else to serverless | Accepted |

## ADR-0001 — Project files and custom skills

**Status: Accepted. Decision date: 2026-10-11.**

### Decision (verbatim)

- **Project on disk in the same layout the CLI uses** (images, job file, caption sidecars with
  response records), so the app and the CLI interoperate and nothing is proprietary. A custom
  skill the user picks is copied into the project (`skill/<name>/`, written as `skill: ./skill/<name>`); the
  job never points outside the project. *(Owner decision, 2026-10-11.)*

### Implementation snapshot

**Implemented for project storage and copied skills.** The app writes the shared job,
sidecar and response-record formats. Selecting a custom skill copies it into the project and
saves the relative reference. The existing project-contract test checks that removing the
original skill and moving or publishing the project preserves that reference and its contents.
See [project storage](../app/Sources/ConceptStudio/StudioProject.swift) and
[project-contract tests](../app/Tests/ConceptStudioTests/ProjectContractTests.swift).

This does not establish complete interoperability for every media source. The Python CLI
resolves a relative skill from its working directory, so run it from the project folder.
Its Hub loader (`src/concept_captioner/sources/hf.py`, archived at `0a39d662`) still cannot load the app's mixed
image/clip datasets correctly; that repair remains required by the
[overnight review decisions](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/docs/process/overnight-review-2026-10-11.md#owner-decisions-on-the-items-above-2026-10-11-afternoon).

**Review repair, 2026-10-11:** Python now retains the loaded job's folder for relative skill
and `.md` profile paths. Explicit CLI overrides remain working-directory-relative. The Hub
imagefolder source reads images and clips by file name, and its sink updates the existing
metadata without forcing mixed media into an image column. Focused offline tests cover a
job loaded outside its folder and exact mixed-media bytes. See [CORE-SPEC](../app/docs/CORE-SPEC.md)
for the current contract and [APP-STATUS](../app/docs/APP-STATUS.md) for the final verification.

## ADR-0002 — ChatGPT plan access and streaming

**Status: Accepted. Decision date: 2026-10-11.**

### Decision (verbatim)

- **Log in with ChatGPT** as an alternative to a key: eligible users can caption with OpenAI
  models on their ChatGPT plan. Captions stream, so progress shows while each one is written.
  Show the active account, available models, plan usage and its management link. Keep
  credentials in Keychain; never silently switch to separately billed API credits.
  *(Owner decision, 2026-10-11.)*

### Implementation snapshot

**Implemented with two display gaps.** Browser sign-in, account selection, model discovery
and selection, plan-access status, Keychain storage, usage-limit errors and the Manage usage
link are present. Selecting the plan route uses its OAuth client or reports an error; it does
not fall through to API-key billing. See [account and model controls](../app/Sources/ConceptStudio/StudioChatGPTViews.swift),
[Keychain storage](../app/Sources/ConceptStudio/ChatGPTAccounts.swift) and
[endpoint selection](../app/Sources/ConceptStudio/StudioEndpointChoices.swift).
The production client's image-caption request succeeded in the
[recorded live check](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#chatgpt-connection-follow-up-2026-10-11);
the owner subsequently confirmed the native connection test succeeded.

The [client consumes streamed events](../app/Sources/ConceptCore/ModelClient/ChatGPTModelClient.swift),
but returns only the completed caption. [UI progress](../app/Sources/ConceptStudio/StudioActions.swift)
advances when each sample settles; visible progress from the stream while that caption is
being written is still missing. Plan usage currently has a management link and limit handling,
but no in-app usage/remaining-allowance display. Both remain requirements.

**Review repair, 2026-10-11:** real ChatGPT text deltas now flow through the client, structured
stage and runner to a display-only per-sample caption preview. Retries and settled, failed or
cancelled runs clear that preview; only a validated completed caption is saved. The owner has
confirmed native sign-in and live captioning with ChatGPT and OpenRouter. The remaining
in-app plan-usage/allowance display is still a requirement; this repair does not close it.

**API boundary check, 2026-11-30:** OpenAI Sign in with ChatGPT (SIWC) OAuth
(`chatgpt.tokens.use.direct`) provides no documented remaining-allowance endpoint (only OIDC
discovery at `auth.openai.com`, `GET /v1/models`, and `POST /v1/responses`), and OpenAI directs
apps not to call internal `chatgpt.com/backend-api` routes. The `Manage usage` link
(`https://chatgpt.com/settings/usage`) and reactive `subscription_sharing_usage_limit_exceeded`
handling remain the supported path.

## ADR-0003 — Money safety and running computers

**Status: Accepted. Decision date: 2026-10-11.**

### Decision (verbatim)

- **Money safety**: price before creating a pod, running cost while it is up, a per-run budget cap
  that stops the pod, an idle watchdog, a warning on quit while a pod runs, and an always-visible
  stop-everything action. Keep the Mac awake while a pod runs; on launch, find pods this app
  created that are still running and show them. *(Owner decision, 2026-10-11.)*

### Implementation snapshot

**Implemented for the tracked rental, with budget and launch-discovery gaps.** The app shows
a price before rental, estimated GPU spend while running, budget and idle stops, quit warnings,
persistent Stop everything controls and a Mac idle-sleep assertion. Provider stop is followed
by status readback. See [rental controls](../app/Sources/ConceptStudio/GPU/GPUJourneyView.swift),
[monitor and stop logic](../app/Sources/ConceptStudio/GPU/GPUWorkspace.swift),
[quit handling](../app/Sources/ConceptStudio/AppLifetime.swift) and
[sleep/reconciliation logic](../app/Sources/ConceptStudio/GPU/GPUWorkspace+Results.swift).

The budget currently measures the rental from its start, so successive training runs share
one cap; it is not yet a per-run cap. [Automatic launch recovery](../app/Sources/ConceptStudio/StudioSession.swift)
only runs when local metadata already records a running/starting pod. With missing or stopped
metadata, discovery waits for GPU configuration through Settings or a GPU screen. Additional
owned running pods are shown with individual Stop controls, outside the tracked rental's cap.

These guards run on the Mac; they do not enforce limits while the app is absent or the Mac is
asleep. The spend figure excludes separately billed saved storage. Existing tests cover the
guard logic, and native provider stop/readback has live evidence; physical sleep behavior,
automatic budget expiry and missing-record discovery at actual launch are not live-verified.

**Pod-side watchdog follow-up, 2026-11-30 (v0.6.0, owner-approved reversal of 2026-10-11 "no pod
self-stop"):** On 2026-11-30 the owner explicitly reversed the earlier "no self-stop on the pod"
operational rule so spending caps and idle stops stay enforced even when the Mac sleeps or
ConceptStudio closes, while keeping Mac-side guards active as a fallback. `podagent`
([watchdog.py](../pod/agent/src/podagent/watchdog.py)) and `ConceptStudio`
([PodWatchdog.swift](../app/Sources/ConceptStudio/GPU/PodWatchdog.swift),
[GPUWorkspace+Watchdog.swift](../app/Sources/ConceptStudio/GPU/GPUWorkspace+Watchdog.swift))
implement `GET`/`PUT`/`DELETE /watchdog` (advertised via `GET /health` `"watchdog": true` and
`"watchdog_pod_key": bool`) under three locked owner decisions:

- **T1 (Pod-scoped key preference & Secure Cloud / vetted-image trust boundary):** `podagent`
  captures any pod-scoped `RUNPOD_API_KEY` from its startup environment into process memory (still
  stripping `RUNPOD_API_KEY` from all child process envs) and prefers that `pod_env` key
  (`stop_credential_source = "pod_env"`), avoiding client key transmission when present. Otherwise,
  ConceptStudio transmits the user's RunPod key via `PUT /watchdog` **only** after live provider
  verification confirms the pod belongs to the active key, runs on **Secure Cloud**, and runs a
  vetted `ghcr.io/rationallyprime/concept-captioner-pod-*` image (using a no-redirect HTTP
  transport that refuses 307/308 redirects, omitting the key on live updates, and never baking it
  into pod creation `env`). On the pod, keys stay strictly in process memory (scrubbed from logs,
  responses, errors, telemetry, disk and child env; never held across awaits; bound to
  `RUNPOD_POD_ID` in production with `400 pod_id_mismatch`), and self-stop is pinned to RunPod
  REST v2 `POST https://api.runpod.io/v2/pods/{pod_id}/action` (`{"action":"stop"}`, preserving
  disk) with bounded-backoff retries until RunPod returns the matching pod in state `EXITED`.
  Both the Mac and podctl verify the provider-reported image before sending an account key.
  The destination is the pod agent's HTTPS proxy on port 8800. Community
  Cloud, unknown-cloud and non-vetted-image pods never receive a client key and arm for local
  service shutdown only while the Mac owns pod-level stop.
- **T2 (Offline completion & disk custody):** When training finishes while ConceptStudio is closed
  or the Mac is asleep, the pod watchdog stops the pod after its idle limit and preserves the
  finished LoRA on the pod's persistent disk or network volume until the user reconnects (while
  ConceptStudio is open, it renews the unsettled-output hold each monitor cycle. Loss of the Mac
  stops those renewals. The agent counts idle time after active work finishes. Hard spending caps always evaluate
  before supervisor locks, bound graceful shutdown, reject new starts with `409 watchdog_triggered`,
  and override idle/custody holds). Recovered output custody persists through stopping, restarting
  and parking the disk until the user confirms that the outputs were saved or authorizes discarding them.
- **T3 (Pre-built vetted GHCR images only):** Custom training container image overrides and UI are
  removed; ConceptStudio exclusively launches and trusts its pre-built vetted
  `ghcr.io/rationallyprime/concept-captioner-pod-*` images.

The owner also confirmed that a lower rental cap set with podctl applies on both the GPU
and the Mac. The pod keeps the rental ceiling and the active run ceiling separately and
enforces the lower amount. The Mac saves an observed rental decrease. Finishing a run
releases its run ceiling. Only an explicit rental increase can raise the rental ceiling.
The agent matches a completion to the run ID that installed the limit. A Mac recovering a
rental preserves the existing run limit and accounts for it locally.

Automated Swift and Python tests cover the shared wire contract. On 13 December 2026 a
Secure Cloud training pod [stopped itself at an already reached cap](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#secure-cloud-spending-guard).
That check left the future cap crossing, disconnected Mac, output recovery and production
image checks open.

## ADR-0004 — Delivery of the trained LoRA

**Status: Accepted. Decision date: 2026-10-11.**

### Decision (verbatim)

- **The trained LoRA reaches the user**: by default, if the user is signed in somewhere the
  LoRA can be pushed to, push it to a private repo there when training finishes; otherwise
  save the `.safetensors` file into the project. Many users have no GitHub or Hugging Face
  account, so saving to disk is a first-class outcome, not an error. Today the push target is a
  Hugging Face model repo, used when a Hub write token is configured. No stop discards a result
  that has been neither pushed nor saved. *(Owner decision, 2026-10-11.)*

### Implementation snapshot

**Delivery and preservation paths are implemented, with permission and privacy gaps.**
Training defaults to a private Hub destination when a token and destination are available.
Local retrieval saves the newest `.safetensors` and run files under the project's
`results/<run-id>/`, verifies their hashes and records the saved result. Ordinary stop is
guarded while finished outputs are uncollected. An explicit Stop anyway or budget stop leaves
those files on network storage and retains pending-result metadata for later retrieval.
See [training destination selection](../app/Sources/ConceptStudio/GPU/GPUWorkspace+Training.swift),
[local retrieval and preservation](../app/Sources/ConceptStudio/GPU/GPUWorkspace+Results.swift)
and the [stop guard](../app/Sources/ConceptStudio/GPU/GPUWorkspace.swift).

The app currently treats any nonempty Hub token as push-capable; it does not verify write
permission first. A failed push can fall back to local retrieval. Also,
[private repository creation](../pod/scripts/push_lora.py) does not privatize an existing
public destination. Neither qualification changes the accepted write-token/private-default
requirement. Earlier private Hub pushes and native FLUX/LTX checkpoint downloads with offline
reopening provide [live transfer evidence](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#live-runs-and-follow-up-checks).

**Follow-up, 2026-12-13.** Since #238 the [Mac dataset client](../app/Sources/ConceptCore/Hub/HubClient.swift)
and [adapter publisher](../pod/scripts/push_lora.py) verify repository visibility with the Hub.
If a destination is public or visibility is unknown, a private upload stops without changing it.
This check is separate from permission to write.

## ADR-0005 — Sandbox compatibility and callback lifetime

**Status: Accepted. Decision date: 2026-10-11.**

### Decision (verbatim)

- **Sandbox-compatible from day one** so the Mac App Store stays an option: user-selected
  folders only, no subprocesses, outbound networking plus a temporary `127.0.0.1` callback
  listener for ChatGPT sign-in. Close the listener on completion, cancellation or timeout.
  *(Owner decision, 2026-10-11.)*

### Implementation snapshot

**Architecture implemented in source; signed sandbox execution remains unverified.** Projects
use user-selected folders, security-scoped access and bookmarks, releasing access on close.
The app source launches no subprocesses. The sign-in listener binds only to `127.0.0.1`;
completion, cancellation, errors and the 600-second timeout share cleanup of the listener and
pending connections. See [project access](../app/Sources/ConceptStudio/StudioSession.swift)
and [callback lifetime](../app/Sources/ConceptStudio/ChatGPTCallback.swift).

Sandbox entitlements are declared, but the preview build does not apply them or sign the
bundle. Native project reopening and browser cancellation have been exercised; those checks
do not prove signed sandbox behavior or an elapsed live timeout. The
[distribution acceptance limits](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#live-runs-and-follow-up-checks)
remain open. Signing work is deferred at the owner's request; the architectural decision
remains in force.

### Clarification, 2026-12-09

- **Summary with owner quotation.** [BETA-PLAN](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/BETA-PLAN.md) put this question to
  the owner: Apple does not accept Sparkle in Mac App Store apps, and Sparkle installs updates
  with its own helper programs inside the app bundle, so may it ship? The recommendation read:
  "allow Sparkle in the Developer ID build only, behind a build flag in one file, so an App
  Store build leaves it out; record that in ADR-0005 as a clarification." The owner answered
  "Recommendation on all five". *(Owner decision, 2026-12-09.)*

The decision above is unchanged: the app stays sandboxed, its own code starts no process, and
a build without Sparkle must remain possible so the Mac App Store stays an option.

## ADR-0006 — Production platform: projects, scenes, Cast & World and one Compute

**Status: Accepted. Decision date: 2026-12-05.**

### Decision (verbatim)

- **Summary.** Redesign shape (answers chosen in the design round): sidebar with two groups ("Make a scene", "Train an adapter", nine steps intact and scoped to the adapter, adapters in a cross-project library); combined Shot page (takes lead, inspector, separate full-window Take review); Take review and the Scene viewer on a dark viewing surface, everything else light; grease-pencil chosen mark. *(Owner decision, 2026-12-05.)*
- **Summary with quotations.** On Compute: the owner answered "Recommendation" to the recommendation "keep the journey's steps and have GPU pods and Monitor open the Compute view filtered to that training job". *(Owner decision, 2026-12-05.)*
- **Summary with owner quotations.** On the name: "If you can think of a better name than Cast & Culture be my guest to change that", then "Cast & World works, go ahead". *(Owner decision, 2026-12-05.)*
- **Summary with owner quotation.** On projects and scenes: "Sorry, but the design has to be that we organise by reusable assets which means either multiple scenes per project or rethinking how assets interact with a project. I'd honestly recommend projects and scenes being separate and you pick a project for each new scene you start." *(Owner decision, 2026-12-05.)*
- **Summary with owner quotation.** On the two build questions put to him (ship one-pod Compute with explicit pod swaps in P2 before a combined image in P6; qualify an H3Forge revision for masked repairs and bring that exact pin change for approval): "go with recommended on both". *(Owner decision, 2026-12-05.)*
- **Summary with owner quotation.** On bringing material from pre-redesign adapter folders into productions (the plan's open decision 1; a built legacy importer copied reference builds, Shots planning and Cockpit renders into a production): "drop the legacy importer". Production projects start fresh; old folders keep opening as adapter journeys and are not changed. *(Owner decision, 2026-12-06.)*
- **Summary with owner quotations.** On where the render node code lives: told that the app's render pod boots the private pod kit, which installs ComfyUI-H3Forge and the ClipLoops cockpit pack from outside this repository, the owner said "So we need to port all relevant code from both H3 Forge and Prime Studios to our concept studio repository". Asked "After the port, should concept-studio be the only place this node code gets changed?", he answered "Yes, one home". This repository becomes the only place that node code changes; the originals are frozen with a pointer here. *(Owner decision, 2026-12-07.)*

### Implementation snapshot

P1 (shell, production folders, Cast & World) merged 2026-12-05; P2 (one Compute) merged 2026-12-06 as 0b630ac; P3 (Shot page, take receipts, Take review) merged 2026-12-06 as 5a1cea0, which also removed the legacy importer per the 2026-12-06 decision. The 2026-12-07 port is planned as slice P4.5. The build plan is [PRODUCTION-PLAN](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/PRODUCTION-PLAN.md); the confirmed design brief is [PRODUCTION-DESIGN](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/PRODUCTION-DESIGN.md).

**Follow-up, 2026-12-13.** P4.5 merged as `f355ca9b` (#137). The [render nodes](../pod/render/custom_nodes/)
now live here. [Serverless H3 operations](../app/docs/SERVERLESS-RENDER.md) use the same
project assets and take records. The [app status](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#training-and-filmmaking-on-main)
covers the training, production and mixed-model checks.

**Follow-up, 2026-12-21.** Asked how the owner's kit pods should take the cockpit code from this repository, given that the P4.5 import left out the cockpit's browser extension and `/mmh3` routes, the owner chose "Swap both, restore web UI in CS": the kit installs H3Forge and ClipLoops from here and the extension and routes return to the pack. *(Owner decision, 2026-12-21.)* This supersedes only the import's removal of the extension and routes. "One home" stands.

## ADR-0007 — Sharing the app: licences, the spending guard and telemetry

**Status: Accepted. Decision date: 2026-12-08.**

### Decision (verbatim)

- **Owner quotation.** On the MiniMax H3 licence, which excludes the EU, the UK, South Korea and the USA: "We will add rendering support for at least one model other than H3 with a more permissive licence where anyone is allowed non-commercial use, stick a warning/notice about the H3 license in the ToS saying the user is responsible for their own actions and not us and call it a fine day." *(Owner decision, 2026-12-08.)*
- **Owner quotation.** On the spending guard (ADR-0003): "I also want us to be very clear that we are offering a convenience to the user, not a guarantee. We don't control the RunPod backend, the users network connection or can guarantee they configure the spending parameters in a way that matches their intent. Accordingly, the threshold to clear before launching is not a 100% certainty it will work under any and all circumstances." *(Owner decision, 2026-12-08.)*
- **Owner quotation.** On knowing what testers hit: "Wire up anon usage and crash data that goes to logfire through OTel!" *(Owner decision, 2026-12-08.)*
- **Summary with owner quotations.** On automatic updates: told that the app has no update mechanism, the owner asked "How hard is it to add Sparkle?" and answered "Yes, plan it" to planning Sparkle, telemetry and the terms together. Planning is approved; adopting Sparkle waits on the ADR-0005 question below. *(Owner decision, 2026-12-08.)*

- **Summary with owner quotation.** On the plan's five open questions, each of which carried a recommendation, the owner answered "Recommendation on all five". That decides: (1) telemetry is on by default for the beta, the switch is shown on the first-launch sheet, nothing is sent before the user presses Continue, and the default is decided again before a public release; (2) Sparkle ships in the Developer ID build only, behind a build flag (recorded under ADR-0005); (3) the update feed is on GitHub Releases in this repository; (5) the terms are accepted on a single first-launch sheet, shown again only when the terms change. *(Owner decision, 2026-12-09.)*
- **Summary with owner quotation.** On question 4, the Logfire project: the plan recommended a new project used for nothing else. In the same message the owner linked his existing `concept-studio` project, which is in Logfire's US region, and wrote "one already exists". The region is thereby settled: app telemetry is stored in the US and the privacy text says so. Whether app telemetry shares that project with the owner's own pod traces or gets its own is put to him once more, because the two statements point in different directions. No code depends on the answer; the project is chosen by the token given to a release build. *(Owner statement, 2026-12-09.)*
- **Summary with owner quotation.** On the second render model: shown the open-weight candidates with their licence terms, audio, keyframe control and adapter training, and a recommendation of LTX-2.5 with Wan 2.2 as the alternative, the owner answered "LTX 2.5". LTX-2.5 is the render model added beside H3. *(Owner decision, 2026-12-09.)*

### Implementation snapshot

Updated 2026-12-13: telemetry (B2), Sparkle updates behind the Developer ID build flag (B1), and
terms, privacy notice, H3 licence notices and non-guarantee spending disclaimers (B3) are
implemented on `main`. LTX-2.5 rendering (B5) merged as `747873f9` (#230). The
[implementation notes](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/LTX-RENDER-PLAN.md#implementation-status-13-december-2026)
cover the per-shot model choice and default for new shots. [App status](../app/docs/APP-STATUS.md)
separates the GPU checks from outstanding live upgrade and Secure Cloud guard tests.
The plan is [BETA-PLAN](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/BETA-PLAN.md).

This record does not change ADR-0003's requirements; it sets the bar for accepting them and requires the app and its terms to describe the guard as a convenience. ADR-0005 is unchanged and carries the Sparkle clarification of 2026-12-09.

The Logfire project: after the trade-off was put to him once more, the owner wrote "And you may create the logfire token" (2026-12-09). He authorised a token and not a new project, and had pointed at his existing `concept-studio` project twice, so the write token was created there. App records are told apart from his pod traces by `service.name = concept-studio-app`. Moving to a project of its own later needs only a new token in a later build.

## ADR-0008 — Retiring the Python captioner and hex-filename reference recovery

**Status: Accepted. Decision date: 2026-12-14.**

### Decision (summary)

- **Retire the original Python captioner (`src/concept_captioner/`) in place** (audit F-08 / D-1):
  Swift `ConceptCore` is the single implementation of the captioning pipeline, and the job file,
  skill directory, profile files and response record are its contract. Keep `podctl`, the pod
  worker scripts, `shots-export`, shared input digests (`tests/fixtures/local-input-digest.json`),
  Hub wire names (`concept-captioner/job.yaml`, `concept-captioner/`), and root Ruff tool settings
  needed by `pod/scripts` and `pod/render`.
- **Retire hex-filename reference recovery on project open** (audit D-5): opening a project leaves
  existing or unreadable files under `references/` untouched on disk without moving or renaming
  them.
- **Default `HubFolderSink` to private** (audit F-15): keep `HubFolderSink` in `ConceptCore`
  recorded as not yet surfaced in the app UI, defaulting omitted repository privacy to private.

### Implementation snapshot

The last commit on `main` containing the Python captioner package is `0a39d662`. Removing `src/`,
root `uv.lock`, root `tests/*.py`, `tests/fixtures/category-video-parity.json`, the root Python CI
job, `Dockerfile.base`'s installation of `concept-captioner[hf]`, Swift parity-only code
(`Skill.pythonRealpath`, `JSONValue.pythonFloatRepr`, prompt SHA-256 hash pins, skill-sync parity
test) and `StudioProjectReferences.swift` leaves `ConceptCore` (`app/Sources/ConceptCore/`) and its
bundled skill (`app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/`), together
with `app/Examples/job.example.yaml` and `app/Examples/skill-example/`, as the sole captioning
implementation and contract.

**Retired capabilities until a native CLI or UI path is built:**

- Terminal commands: `concept-captioner run`, `concept-captioner hf pull`, `concept-captioner hf
  push-job`, `concept-captioner hf fetch-job`, `concept-captioner show-prompt`, and
  `concept-captioner validate`.
- Hub caption write-back: `HubFolderSink` remains in `ConceptCore` (now defaulting omitted
  `private:` to `true` and verifying privacy before upload), but has no app screen or CLI caller
  yet.

**16 December 2026.** [PR #324](https://github.com/RationallyPrime/concept-studio/pull/324)
restored Terminal captioning and private Hub write-back through `ConceptStudio caption`.
[PR #416](https://github.com/RationallyPrime/concept-studio/pull/416) later aligned the
caption guidance and profile names. See the [native commands](../app/docs/manual/Manual.md#optional-appendix-for-terminal-users). Hub caption
write-back remains a Terminal operation.

## ADR-0009 — Pods for adapter training, serverless for everything else

**Status: Accepted. Decision date: 2026-12-27.**

### Decision (verbatim)

The owner wrote: "btw, I think I want pod rental to only happen for adapter training, all rendering
should go through serverless endpoints". On H3 Lab, the Cockpit screen: "So shouldn't we just hide
H3 lab behind the advanced interface? And the same for captioning with your own model on a rented
GPU, and make everything else use serverless. Everything besides adapters, that is." The
owner then approved the part that needs no new workers with "Build it".

### Implementation snapshot

**27 December 2026.** The following describes the original transition.

- A shot's **Render…** opens the serverless review. It queues on a pod only when a render pod is
  already rented, or when the shot has a timed guide or an LTX setting the workers don't support.
  An adapter that is only on this Mac needs a render pod rented first; the refusal says so.
- A serverless take can run beside a training pod.
- The Cockpit and captioning on a rented GPU show with Advanced on, or while already in use.
- Render rentals stay until each feature that depends on one has a serverless route. No feature
  was removed.

**28 December 2026.** [The later queue screening](../app/docs/SERVERLESS-RENDER.md#screening-the-render-queues)
covers the subsequently added render paths. Current source submits new takes and retries
to Serverless even during training. Existing rental jobs can still be collected. See
[the manual](../app/docs/manual/Manual.md#manage-cost-and-storage) for recovery and uploads.

**Open:** whether to retire the Cockpit screen altogether. The 2026-12-14 decision not to lose
capabilities still applies, so any control worth keeping moves to a shot's Advanced settings first.
