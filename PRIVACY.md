# ConceptStudio and your data

*Version 3, 31 December 2026.*

In short: your projects stay on your Mac and in accounts that are yours. The only thing we
receive is a small set of usage and crash reports, and only while you leave sharing switched
on. The reports carry a random install ID, not your name or your accounts.

"We" is Hákon Freyr Gunnarsson, who makes ConceptStudio.

## 1. What stays on your Mac

Your projects: pictures, clips, captions, adapters, renders and their settings. Importing from
Apple Photos brings the pictures you pick into your project; it sends nothing anywhere.

Your keys and sign-ins are stored in your Mac's Keychain. If you tell Studio which AI plans you
pay for, the answer stays on your Mac. So does your answer to whether a film may go to AI labs.

Each film's folder keeps an Undo history with earlier versions of what you wrote, so it goes with
the folder if you copy it or give it to someone. The budgets you give AI apps are recorded on your
Mac: the film's name, the app's name, the task it described, the amounts and what each job cost or
why it failed. Searching a film reads its files on your Mac and saves nothing.

Mac notifications about finished work are made on your Mac. Their wording is fixed: they never
name a film, project or file, and hold no caption or prompt.

**Report a problem** opens a draft on GitHub, in your browser, or in your mail app. It is filled
in with the app and macOS versions. Nothing is posted until you send it. Opening the GitHub draft
shows GitHub those versions.

## 2. What goes to services you choose

ConceptStudio sends your material only to services you connect yourself. Each receives it
under its own terms, in your account. Before anything from a film first goes to an AI lab, Studio
asks you, once for each film. A server of your own isn't a lab. This question does not cover an AI
app you connect, which reads as described below.

- **The AI provider you choose** (Google, Anthropic, OpenAI, xAI, Meta, OpenRouter, Vercel AI
  Gateway, Pydantic AI Gateway or a server of your own) receives the material needed for the
  feature you ask it to run. A gateway passes it on to the company whose model you chose.
  - *Captioning* sends each picture or clip you caption, with the captioning instructions, your
    concept descriptions and your trigger words. Re-captioning with a note also sends the note and
    the caption the picture has now.
  - *Clips* reach a model in one of two ways, here and wherever else a clip is sent. Google's
    Gemini (also through Pydantic AI Gateway), Meta's Muse, models on OpenRouter and your own
    server receive the video file itself, which can carry its sound and the file's metadata.
    Anthropic, OpenAI (by key or ChatGPT plan), xAI, Vercel AI Gateway, Pydantic AI Gateway's
    other routes and any model Studio knows takes no video receive numbered still frames from
    the clip, without its sound.
  - *Dataset advice* sends a sample of your pictures at reduced size, or a few frames of each
    sampled clip, with your concept descriptions, the samples' file names and the app's own
    warnings about them.
  - *Describing a RefPack* sends a few of its pictures at reduced size, up to two of its clips
    and its audio, with their file names.
  - *Writing and checking shot prompts, staging, take names and help* send the words involved,
    such as your shot text, directions and the names of the film, scene, shot and cast.
    Checking a shot's wording also sends the words of the shots before and after it, the
    descriptions and wardrobe of its cast, and the screenplay passages linked to it. Writing a
    shot's prompt sends the same, and why you rejected earlier takes of it.
  - *Director's notes and cut review* send still frames from your takes, with your note, the
    shots' words and names, the screenplay passages linked to them and why you rejected takes.
    A director's note also sends the shots before and after, and the descriptions and wardrobe of
    the cast. Cut review also sends the sound of the cut to a model that can hear.
  - *Reading training samples* sends sample pictures, or the first frame of sample clips, with the
    prompts that made them.
  - *Voice auditions* send the line and your voice direction to Gemini or OpenAI, whichever
    voice you chose. A Grok voice sends the line and its language to xAI, without the direction.
  - *Make or edit with AI* sends your direction, selected pictures and any markup to the
    image provider you choose. Keeping a result saves a receipt beside the picture in your
    project, including the prompt, input names and hashes, settings, markup and usage.
  - *Improve prompt* sends your direction, the frame shape and the pictures the direction is
    about, made smaller, to the model shown for **Improve a picture direction** under Models in
    Settings. Marks you drew are drawn onto the first picture. For an H3 Image still these are the
    picture being edited, or one picture of each person and thing you chose, with their names.
  - *Concept drafting* sends the description you type and up to eight of your training pictures
    at reduced size, or a few frames of a clip.
  - *Help* sends the question you type under “How do I…” and parts of the user manual.
  - *Ask what this means*, on an error Studio doesn't recognise, sends the error text. Studio
    first takes out keys and tokens, file paths, the names of picture, clip and sound files,
    email addresses, and the words of your open film and training set that it recognises. A web
    address is cut down to its host. It can't recognise everything, so you can read the exact
    text before you send it.
  - *Reference mapping* sends the picture, your reference pictures and your concepts.
- **An AI app you connect to Studio** (for example Claude or ChatGPT, from **Accounts & settings
  → Connect an AI app**) receives what it asks for from the films and training sets you have opened:
  names of films, scenes, shots and characters; shot text, the screenplay and Cast & World
  descriptions; details of takes and the cut, including your verdicts and reasons, failures and the
  words sent to a model; cost estimates; what you have selected in Studio; still frames from takes,
  blocking and Cast & World pictures; and a training set's captions, pictures and stills from its
  clips. When it helps with setup it also learns which steps are done, and what went wrong with an
  account check, never a key. A job it starts within a budget you approved sends what the same
  button in Studio would send.
- **RunPod** receives requests made with your RunPod key to rent, check and stop computers,
  including the time by which each rented computer must stop. If you connect by email, your
  address and then the six-digit code go straight from your Mac to RunPod, which returns a key
  for your account. Studio keeps the key in your Keychain and does not save the address or code.
  **Serverless workers** receive the prompts, settings and media needed to render or
  build a RefPack. A continued Cockpit run can include earlier clips and their prompts.
  They get links that expire for your private files on Hugging Face. For a model that asks for
  an account, they use a read-only approval saved as a secret in your RunPod account.
  **The computer you rent** receives the pictures, clips and captions of the job you start on
  it. Training pictures and captions go straight from your Mac to that computer, and are
  published only if you choose to publish them.
  On Secure Cloud, if you are signed in to Hugging Face, the computer also gets that sign-in, or
  the write token you pasted. It can change your Hugging Face repositories, not only read them.
  The computer uses it to download models and your private files, and to publish what you chose
  to publish, such as the adapter. A computer on Community Cloud never gets it.
  On Secure Cloud, running one of ConceptStudio's own images, it may also receive your RunPod
  key so that it can stop itself. For Secure Cloud rentals your Hugging Face sign-in or token,
  and your Logfire token if you saved one, are also stored as secrets in your RunPod account so
  that the rented computer can read them. Those copies stay there after the pod is removed,
  until you delete them in RunPod.
- **Hugging Face** receives the datasets and adapters you choose to publish, in your account.
  Studio can also store RefPacks, prepared H3 inputs and files you agree to stage for
  a render in private datasets on your account. These can include local adapters,
  pictures, voices, movies and saved runs. They can stay there after the job ends.
  You can manage them on Hugging Face. Removing files can prevent retries. When a take uses an
  adapter or another private file, the worker downloads it through a link that expires after about
  an hour, or with a read token if you pasted one. An adapter that exists
  only on your Mac is first uploaded to your own private storage there, after you agree. The
  same will apply to pictures once they can use adapters, which they can't yet.
  New repositories are private unless you choose otherwise.
- **Your own Logfire project,** only if you save a Logfire token in Settings: rented computers
  then send their timings and states there. Never pictures, clips or captions.

The app also fetches public lists of models and prices from these services, and the Developer
ID build asks GitHub once a day whether an update exists. Like any website, those services see
the internet address the request comes from. You can turn the daily update check off in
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
