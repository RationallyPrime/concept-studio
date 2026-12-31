# ConceptStudio and your data

*Version 2, 13 December 2026.*

In short: your projects stay on your Mac and in accounts that are yours. The only thing we
receive is a small set of usage and crash reports, and only while you leave sharing switched
on. The reports carry a random install ID, not your name or your accounts.

"We" is Hákon Freyr Gunnarsson, who makes ConceptStudio.

## 1. What stays on your Mac

Your projects: pictures, clips, captions, adapters, renders and their settings. Importing from
Apple Photos brings the pictures you pick into your project; it sends nothing anywhere.

Your keys and sign-ins are stored in your Mac's Keychain.

## 2. What goes to services you choose

ConceptStudio sends your material only to services you connect yourself. Each receives it
under its own terms, in your account.

- **The AI provider you choose** (for example Google, Anthropic, OpenAI or OpenRouter) receives
  the material needed for the feature you ask it to run:
  - *Captioning* sends each picture or clip you caption, with the captioning instructions, your
    concept descriptions and your trigger words. A clip is sent as the whole video file, which
    can carry its sound and the file's metadata.
  - *Dataset advice* sends a sample of your pictures at reduced size, or a few frames of each
    sampled clip, with your concept descriptions, the samples' file names and the app's own
    warnings about them.
  - *Make or edit with AI* sends your direction, selected pictures and any markup to the
    image provider you choose. Keeping a result saves a receipt beside the picture in your
    project, including the prompt, input names and hashes, settings, markup and usage.
  - *Improve prompt* sends your direction and text instructions to your shot prompt model.
    It includes the number of pictures, frame shape and whether markup is present. It sends
    no pictures or markup.
  - *Concept drafting* sends the description you type.
  - *Reference mapping* sends the picture, your reference pictures and your concepts.
- **An AI app you connect to Studio** (for example Claude or ChatGPT, from **Accounts & settings
  → Connect an AI app**) receives what it asks for from the films you have opened: names of films,
  scenes, shots and characters, details of takes and the cut, cost estimates, still frames from takes and
  passages of the film's screenplay.
- **RunPod** receives requests made with your RunPod key to rent, check and stop computers.
  **Serverless workers** receive the prompts, settings and media needed to render or
  build a RefPack. A continued Cockpit run can include earlier clips and their prompts.
  Workers can use read access saved in your RunPod account to fetch models and inputs.
  **The computer you rent** receives the pictures, clips and captions of the job you start on
  it, and the sign-ins that job needs, such as your Hugging Face token to download a model.
  On Secure Cloud, running one of ConceptStudio's own images, it may also receive your RunPod
  key so that it can stop itself. For Secure Cloud rentals your Hugging Face token, and your
  Logfire token if you saved one, are also stored as secrets in your RunPod account so that the
  rented computer can read them. Those copies stay there after the pod is removed, until you
  delete them in RunPod.
- **Hugging Face** receives the datasets and adapters you choose to publish, in your account.
  Studio can also store RefPacks, prepared H3 inputs and files you agree to stage for
  a render in private datasets on your account. These can include local adapters,
  pictures, voices, movies and saved runs. They can stay there after the job ends.
  You can manage them on Hugging Face. Removing files can prevent retries.
  New repositories are private unless you choose otherwise.
- **Your own Logfire project,** only if you save a Logfire token in Settings: rented computers
  then send their timings and states there. Never pictures, clips or captions.

The app also fetches public lists of models and prices from these services. It reads its own list
of recommended models from GitHub each time it opens, and the Developer ID build asks GitHub once
a day whether an update exists. Like any website, those services see the internet address the
request comes from. You can turn the daily update check off in
**Accounts & settings → App updates**.

## 3. What we receive

Only the reports below, and only while **Share usage and crash reports** is on. It
starts on for the beta. You choose on the "Before you start" sheet, before anything is sent,
and can change it at any time in **Accounts & settings → Beta reports**.

Reports go to Pydantic Logfire and are stored in the United States. Access to the project
that holds them is restricted, so that only Hákon can read them. They tell us which features
people use and where the app crashes.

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
serial number. That makes the reports pseudonymous rather than anonymous: they do not say who
you are, but one install's reports can be told apart from another's. The reports do not
contain your internet address, though Logfire's servers, like any, see the address a report
comes from.

## 4. Your controls

- **Turn sharing off** in Accounts & settings → Beta reports. Requests still on their way are
  cancelled.
- **Show what was sent** lists the last 12 reports this Mac uploaded, word for word.
- **Reset install ID** gives later reports from this Mac a new random ID.
- **Ask what we hold, or have it deleted:** write to <privacy@sokrates.is> with your install
  ID, which you can read in Show what was sent.

Every report is deleted 30 days after it was sent. Once you turn sharing off, nothing from
your Mac is left with us 30 days later.

## 5. The legal footing

We collect these reports because we have a legitimate interest in knowing where the app fails
and which features are used, so that we can fix and improve it. The app works the same without
them. You can object at any time, and switching sharing off is all it takes.

The reports are stored for us by Pydantic Logfire, on Google Cloud in the United States.
Pydantic handles them on our behalf under its data processing terms. For data sent from the
European Economic Area to the United States, those terms rely on the European Commission's
Standard Contractual Clauses.

You can ask what reports we hold from your install and ask for them to be deleted, at the
address in section 4. If you think we have handled your data wrongly, you can complain to the
data protection authority in your country.

## 6. Changes

If this page changes in a way that matters, the app shows the "Before you start" sheet again.
