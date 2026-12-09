# ConceptStudio and your data

*Draft of 2026-12-09, not yet approved by the owner. Version 1.*

In short: your projects stay on your Mac and in accounts that are yours. The only thing we
receive is a small set of anonymous usage and crash reports, and only while you leave sharing
switched on.

"We" is Hákon Freyr Gunnarsson, who makes ConceptStudio.

## 1. What stays on your Mac

Your projects: pictures, clips, captions, adapters, renders and their settings. Importing from
Apple Photos brings the pictures you pick into your project; it sends nothing anywhere.

Your keys and sign-ins are stored in your Mac's Keychain.

## 2. What goes to services you choose

ConceptStudio sends your material only to services you connect yourself. Each receives it
under its own terms, in your account.

- **The captioning provider you choose** (for example Google, Anthropic, OpenAI or OpenRouter)
  receives the pictures and clip frames you ask it to caption, together with the captioning
  instructions and your trigger words.
- **RunPod** receives requests made with your RunPod key to rent, check and stop computers.
  **The computer you rent** receives the pictures, clips and captions of the job you start on
  it, and the sign-ins that job needs, such as your Hugging Face token to download a model.
  On Secure Cloud, running one of ConceptStudio's own images, it may also receive your RunPod
  key so that it can stop itself.
- **Hugging Face** receives the datasets and adapters you choose to publish, in your account.
  New repositories are private unless you choose otherwise.
- **Your own Logfire project,** only if you save a Logfire token in Settings: rented computers
  then send their timings and states there. Never pictures, clips or captions.

The app also fetches public lists of models and prices from these services, and the Developer
ID build asks GitHub once a day whether an update exists. Like any website, those services see
the internet address the request comes from. You can turn the daily update check off in
**Accounts & settings → App updates**.

## 3. What we receive

Only the reports below, and only while **Share anonymous usage and crash reports** is on. It
starts on for the beta. You choose on the "Before you start" sheet, before anything is sent,
and can change it at any time in **Accounts & settings → Beta reports**.

Reports go to Pydantic Logfire and are stored in the United States, in a project only we can
read. They tell us which features people use and where the app crashes.

**Never sent.** File or folder paths, project, scene, shot or adapter names, triggers,
captions, prompts, pictures, clips, error messages, account names, API keys, pod IDs or Hugging
Face repository names.

**What is sent.**

| Report | Contents |
| --- | --- |
| Every report | app name, app version, build number, macOS version, chip family, resettable install ID, random ID for this launch, event time, random trace and span IDs for usage events |
| App launched | previous exit, when known |
| App quit | session length in seconds |
| Project opened | kind of project |
| Training step reached | step reached, built-in base model |
| Captioning run | provider prefix, image count (range), number written, number failed, critic on or off |
| Rental started | GPU family, Secure or Community cloud, when known, kind of pod image |
| Rental ended | GPU family, Secure or Community cloud, when known, kind of pod image, end reason, when known, elapsed minutes (range) |
| Training run ended | built-in base model, outcome, elapsed minutes (range) |
| Render submitted | render route |
| Render ended | render route, outcome, elapsed seconds (range) |
| Scene exported | outcome |
| Update installed | previous build number, installed build number |
| Operation failed | kind of operation, error type |
| Crash diagnostic | app version that crashed or hung, build number that crashed or hung, signal number, exception type number, stack frame addresses, binary IDs and offsets |
| Hang diagnostic | app version that crashed or hung, build number that crashed or hung, stack frame addresses, binary IDs and offsets |

The same list is shown in the app, on the sheet and in Settings. The app builds its list from
the code that writes the reports, so if this page and the app ever differ, the app is right.

The install ID is a random number made on your Mac. It lets us count installs and tell one
install's reports from another's. It is not linked to your name, your accounts or your Mac's
serial number. The reports do not contain your internet address, though Logfire's servers,
like any, see the address a report comes from.

## 4. Your controls

- **Turn sharing off** in Accounts & settings → Beta reports. Requests still on their way are
  cancelled.
- **Show what was sent** lists the last 12 reports this Mac uploaded, word for word.
- **Reset install ID** gives later reports from this Mac a new random ID.
- **Have your reports deleted:** send us your install ID, which you can read in Show what was
  sent. [Owner to decide: the address for these requests.]

[Owner to decide: how long reports are kept.]

## 5. Changes

If this page changes in a way that matters, the app shows the "Before you start" sheet again.
