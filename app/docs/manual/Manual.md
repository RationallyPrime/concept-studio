## Start here

At dusk Nora counts the windows lighting up across the city. Later, stranded at a bus stop, she spots a light in the glass that tells her where to go. You decide how long it takes her to notice.

Start with [the free edit](#make-your-first-cut-for-free). Choose a close-up, trim it and export a movie before connecting an account. To build *City Lights* yourself, begin with [Your first scene](#your-first-scene). Both routes use the same film.

The four checkpoints are snapshots of that film. Offline, open *index.html* beside this PDF for local downloads. Keep working in one folder. Open a later snapshot only if you want to skip ahead or compare your work. Unpack it in a fresh folder so you keep your changes.

## Contents

**I  /  Your first scene**

1. [Find your way around](#find-your-way-around)
2. [Your first scene](#your-first-scene)
3. [Set up the night bus shot](#set-up-the-night-bus-shot)
4. [Rehearse in Blockout](#rehearse-in-blockout)
5. [Connect accounts](#connect-accounts)
6. [Render a take](#render-a-take)

**II  /  Cast and direction**

7. [Build the rooftop scene](#build-the-rooftop-scene)
8. [Direct the rooftop shot](#direct-the-rooftop-shot)
9. [Build a cast you can reuse](#build-a-cast-you-can-reuse)
10. [Match references to the shot](#match-references-to-the-shot)
11. [Work with RefPacks](#work-with-refpacks)
12. [Guide the opening and closing frames](#guide-the-opening-and-closing-frames)

**III  /  Editing and finishing**

13. [Compare takes](#compare-takes)
14. [Cut the scene](#cut-the-scene)
15. [Repair a detail or replace a set](#repair-a-detail-or-replace-a-set)
16. [Finish and export](#finish-and-export)

**IV  /  Advanced rendering and costs**

17. [Manage cost and storage](#manage-cost-and-storage)
18. [Direct a more demanding shot](#direct-a-more-demanding-shot)
19. [Try the same scene with Ingredients](#try-the-same-scene-with-ingredients)

**V  /  Adapter training**

20. [Train an adapter](#train-an-adapter)
21. [Caption, train and keep the result](#caption-train-and-keep-the-result)
22. [Import and compare adapters](#import-and-compare-adapters)

**VI  /  Reference**

23. [Connect an AI app](#connect-an-ai-app)
24. [Resolve common issues](#resolve-common-issues)
25. [Shortcuts and project files](#shortcuts-and-project-files)
26. [Glossary](#glossary)
27. [Optional appendix for Terminal users](#optional-appendix-for-terminal-users)

---

**I  /  Your first scene**  ·  Chapter 01

## Find your way around

Use a Mac with Apple silicon running macOS 15 or later. Open the disk image and drag **ConceptStudio** into *Applications*. Launch the copy in Applications. Choose your sharing preferences and select **Continue**.

![The opening screen offers the City Lights practice film and a new film, with adapters below.](Images/welcome.png)

*The first time, Studio offers the practice film. After that it opens on the film you left, with your other films and adapters below. **Continue** returns to the same scene.*

### Make your first cut for free

1. Choose **Open City Lights…** on the opening screen and pick where to keep your copy. Open *Rooftop scene*. If you already have films in Studio, download [03 · Edit](City%20Lights.zip) instead, double-click the ZIP in Finder, then choose **File → Open project…** and select the unpacked *City Lights* folder.
2. In *Arrival → Takes*, select *Take 3*. Choose **Compare in Take review**. Put Take 1 on A and Take 3 on B. Choose **Side by side**. Did you look at Nora first or at the city?
3. Return to **Takes**, select Take 3 and click **Choose**. Open **Edit**. Play from *Skyline* through *Railing*. Drag the right edge of *Arrival* one second earlier. The three shots now last 14½ seconds. Play again. Which cut makes you wait for her to turn?
4. Under **Export**, choose **One movie**. Click **Export scene**, then **Choose folder…**. Open the movie and watch the join. If Nora looks away too soon, put half a second back.

### What’s new since 1.3

- RunPod connects with [a code sent to your email](#set-up-a-serverless-take).
- One list shows [the language model for every job](#choose-a-model-for-each-job) and the account that pays.
- Every main screen has [Help](#help-while-you-work), and a failure says [what happened and what to do](#read-a-failure-message).
- [Find anything in your film](#find-anything-in-your-film) from one search box.
- [Let an AI app set Studio up](#let-an-ai-app-set-studio-up), work on your film and, [within an amount you approve](#let-an-ai-app-spend-money), render it.
- The buttons that ask a model now [see more of your film](#what-the-model-is-given).
- A film has [one Undo](#try-an-alternative-safely), and Studio never saves over words it hasn’t shown you.
- One Hugging Face sign-in [replaces the pasted token](#know-which-key-does-what).
- Grok and Muse can [make pictures](#choose-a-starting-picture), and Grok can [read lines](#audition-a-voice-for-nora).

### From production to edit

Follow a shot from the project folder to the cut.

| In the film | In City Lights |
|---|---|
| Production → scenes | *City Lights* contains *Rooftop scene* and *Night market*. |
| Scene → shots | *Rooftop scene* contains *Skyline*, *Arrival* and *Railing*. |
| Shot → takes | *Arrival* has three framings. Choose one for the cut. |
| Edit → placements | A placement uses the chosen take with its own start and end. |

The production is the folder on disk. Its scenes share people, clothes and places in **Cast & World**.

**Production** numbers the scenes in the order of the story. Open the menu on a scene to use **Move earlier**, **Move later** or **Move before**. The order belongs to the film, so a scene keeps its place when you rename it.

Use a shot twice and you can trim each placement separately. Choose another take and both placements switch together.

### Pick up where you left off

| Open this checkpoint | What you get |
|---|---|
| [01 · Rehearsal](01%20Rehearsal.zip) | After chapter 4. One bus shot with two marks for Nora. |
| [02 · Direction](02%20Direction.zip) | Chapters 7–12. Both scenes, four assets and the first frame for *Arrival*. No takes yet. |
| [03 · Edit](City%20Lights.zip) | Chapters 13–14. Six clips, a screenplay to link and two notes on the rooftop cut. |
| [04 · Screening](04%20Screening.zip) | Chapter 16 onwards. A linked screenplay, a tighter edit and both scenes ready to export. |

The rooftop takes use different crops of one photograph. The bus clip is a silent Blockout rehearsal. These let you practise timing and framing without paying for generated footage. To keep your own film, continue in its folder and use your own takes.

### Find anything in your film

Choose the magnifying glass at the top of the window, or **Edit → Search film…**, or press `Command-Shift-F`. Type a few words. Studio looks in scene and shot names, shot text, soundscape and music, Blockout notes and spoken lines, take names, the reasons in your verdicts, repair and blind A/B notes, the script, Cast & World, and the captions of the training sets your film uses. Capitals, accents, the kind of quote mark and half-typed words don’t matter. With several words, all of them must be there.

Each result says what it is and where. Click it, or use the arrow keys and `Return`, to go there. With only a training set open, the box is called **Search captions**. Lines and directions in **Voice casting…**, notes in the cut review and prompts already sent are not searched. Nothing is saved to disk for the search.

### Help while you work

Every main screen has **Help** at the top right. It opens this manual in its own window, at the part about that screen. The opening screen, Settings, account setup, the render review, take review, the viewer for pictures and clips and most failure messages that open their own window have the same button. **Help → Help for This Screen**, or `Command-Option-/`, does the same from the menu bar.

At the top of that window, under **How do I…**, you can ask a question in your own words. Studio sends the question and parts of this manual to the model shown under **Models**, answers, and links to the part it used. A failure Studio doesn’t recognise has **Ask what this means**. Studio first takes out keys, file paths and your own words, and you can read the exact text before you send it. Your provider can charge for both.

**Definitions**, with a book icon, explains the words on a shot or training screen. For the whole list, open **Help → ConceptStudio Help → Glossary**. Leave **Advanced** off for your first scene so you can concentrate on the picture and the timing. Hiding the extra controls keeps your settings.

[Contents](#contents)

---

**I  /  Your first scene**  ·  Chapter 02

## Your first scene

### Start with the bus stop

A night bus passes without stopping. Nora watches it go, checks the timetable and sets off for the market. We’ll stage this ending first, then build the rooftop scene that leads to it.

1. Choose **File → New scene**. Enter *Night market* in **Name**. This is the scene title.
2. Under **Project**, choose **New project**. Name it *City Lights*. If you tried the free edit, put your own version in a different parent folder, such as *My films*.
3. Keep *City Lights* selected. **Shape** starts on **9:16**, for a phone held upright. Change it to **16:9** so the bus has room to cross the frame. Leave **Style** on **Photorealistic**. Every new shot in the film starts with them.
4. Choose **Start scene**.

![Night market is the scene name. City Lights is the new project, with Shape set to 16:9 and Style set to Photorealistic.](Images/new-film.png)

*A new film asks for its shape and style. For a film that already has scenes, the same place offers a cast to copy.*

Check the sidebar. You should see only *Night market*, with one shot and an empty **Cast & World**. If *Rooftop scene* is already there, you opened a later checkpoint.

[Contents](#contents)

---

**I  /  Your first scene**  ·  Chapter 03

## Set up the night bus shot

### Frame the action

1. Select the first shot under *Night market*. In **Setup**, enter *The wait* under **Shot name**.
2. Under **Production** on the left, check that **Aspect Ratio** is **16:9**. That leaves room for the bus to cross the frame. **Resolution** shows the picture size in pixels.
3. Set **Duration** to five seconds. That gives Nora time to watch the lights fade before she looks down. Leave the other settings as they are.
4. Check that **Style** is **Photorealistic**, as shown below. Enter the description below in **Creative Direction → Shot**. Leave both frame sources set to **None** in **Staging** so the words guide the picture.

> A passenger stands under a glass bus shelter at night. The camera stays across the road. Headlights sweep from left to right across the passenger’s face. The passenger watches them disappear, then looks down at the timetable. Rain taps the glass. We hear tyres on wet asphalt.

![The wait in Setup. Photorealistic is selected under Style. The wide shot of the bus shelter is set to five seconds.](Images/ltx.png)

*The example uses Photorealistic. Check the shape and duration on the left.*

### Check the rhythm before rendering

Open **Edit** for *Night market*. If the cut is empty, choose **Add shot** and select *The wait*. Play the storyboard to judge the length. Follow **Rehearse in Blockout** to give the figure a path across the frame.

You can rehearse the whole scene here without a render. The passenger is a stand-in. You’ll give her a face in chapter 9.

[Contents](#contents)

---

**I  /  Your first scene**  ·  Chapter 04

## Rehearse in Blockout

In the scene sidebar, select *The wait*. Open **Staging** and choose **Open Blockout**. You can also select a placement in **Edit** and choose **Open shot** to return to its controls.

![Night market in Scene view with Nora selected at frame 82 in front of the bus shelter. The inspector offers Add mark here.](Images/blockout.png)

*The finished rehearsal at frame 82. Nora has taken one step. Select her in Scene view to see her marks, then switch to Shot camera to check the framing.*

### Place the passenger

The film runs at 24 frames per second. In [01 · Rehearsal](01%20Rehearsal.zip), the set and marks are ready. Play the shot and check the timing. To build it yourself, start with an empty shot.

1. In **Library**, add *Woman* and name her *Nora* in the inspector. Place *Bus Shelter* behind her and *Park bench* to her right. Add *Bus* between Nora and the camera. Name it *Night bus*.
2. Set the lens to 24 mm. Select the bus. At frame 0, place it just off the left edge and click **Add mark here**. At frame 60 (2.5 seconds), move it past the right edge and add another mark.
3. Select Nora at the start and click **Add mark here**. Hold her there for 2.5 seconds. Move the playhead to frame 82. Select Nora, move her one step toward the timetable and click **Add mark here** again.
4. Play through the marks. To cancel a drag in camera view, press Escape before releasing the mouse.
5. Choose **Return to shot**. Play the placement in **Edit**. A storyboard follows the staged action. A selected opening picture stays still.

### Try a different camera move

Select the subject. Choose a **Camera move** and check the name in the inspector. **Apply camera move** replaces the shot’s camera marks. For the bus, keep the camera still so the passing light carries the motion.

### Check the rehearsal

The large block crossing the lens is the bus. Nora waits for it to clear before she moves. At frame 82 she should be one step closer to the timetable. To continue free, skip the next two chapters and [build the rooftop scene](#build-the-rooftop-scene).

[Contents](#contents)

---

**I  /  Your first scene**  ·  Chapter 05

## Connect accounts

Choose **Finish setup** under **Generation** on the right. Checking your accounts doesn’t start a rental. In this walkthrough, paid work begins only when you confirm **Render one take**.

### Before you pay

Planning, Blockout, comparing the supplied takes, cutting and exporting cost nothing. *H3* and *LTX* are video models. A *RefPack* stores prepared reference pictures or clips for reuse. Generating video and building a pack use rented computing time. AI writing, voices and stills can carry separate charges.

[RunPod billing](https://docs.runpod.io/accounts-billing/billing) says you can start with $10 in credit. Check the minimum shown for your payment method. That deposit funds your balance. The $0.18 for *Arrival* in this film is a teaching example. For your first five-second take, check the actual rate and estimated charge in **Render…**. At $4 an hour, three minutes of execution would cost $0.20 before startup and idle time. Cancel if the estimate is higher than you want.

### Set up a serverless take

1. **RunPod · Render and build RefPacks**. Serverless means RunPod provides a computer for the job and handles shutdown. Type your email address and choose **Email me a code**. Type the six digits from RunPod’s email and choose **Connect**. This works for a new or an existing account. Studio receives an **API key**, the private code that connects it to your account, and keeps it in your Mac’s Keychain. RunPod charges against money you add first, so use **Add money at RunPod** once you’re connected. You can close setup to read your email and come back. New to RunPod? You can instead choose **Sign up for RunPod** and sign up with Google. RunPod then adds bonus credit once you load $10. An account made with an email code does not get that bonus.
2. **Hugging Face · Sign in for your own files**. Studio lists this only when a take uses RefPacks, adapters or other private or large files, including sequences and rerolls. Choose **Sign in with Hugging Face** and approve in your browser. Studio keeps those files in your private storage and gives the worker a link to each one. The worker is the computer that renders the shot. The links expire, and the worker never gets your sign-in. A plain H3 take needs no Hugging Face account once its model is open to everyone.
3. **Access to the render model**. If Studio says the model is open, there is nothing to do. Otherwise open its page from setup, sign in with the same Hugging Face account and accept the terms there. Studio then also lists **Hugging Face · Give the worker read access**. Choose **Approve read access** there. This second approval can only read, because the worker holds it while it downloads the model. LTX-2.5 needs this.
4. Return to Studio and choose **Check again**. Expand any outstanding row. When every listed row shows **Connected**, choose **Done**.

![Set up filmmaking lists RunPod, worker read access and render model access under For your serverless take. Check again and Continue later appear below.](Images/accounts.png)

*Open any unfinished row. You can leave the other services for later.*

### Paste a RunPod key instead

After a wrong code, Studio says how many tries you have left. If the email doesn’t arrive, choose **Send a new code**. When a code has expired or you’ve used your last try, Studio goes back to your email address. Choose **Email me a code** again. RunPod does not send keys by email to accounts with two-factor sign-in, a company sign-in or an organisation. Paste a key instead.

To paste a key, open [RunPod Credentials](https://docs.runpod.io/get-started/credentials) and choose *API Keys → Create API Key*. Name the key and choose *Restricted*. Studio needs read/write access to set up the worker (templates, endpoints and secrets) and to submit, check and cancel Serverless jobs. A read-only key cannot start a take. Copy the key into a password manager when you create it. In setup, enter it under **RunPod API key** and choose **Check and save**.

After an email sign-in, Studio reads what the new key can open and names anything it can’t. It can’t try making a queue without changing your account, so only your first render shows that. **Check key again** repeats the check. If you change the key later, Studio keeps your Hugging Face sign-in and, for the same account, the queues it made. Studio won’t connect a new key by email or in setup while work is running on RunPod. **Settings** asks first, because a missing key or one for another account can’t stop that work.

### Choose a model for each job

Language models write captions and shot prompts, check wording and review your cut. H3 or LTX makes the video. Changing one doesn’t change the other.

Connect an account in **Settings** under **Connect a model account**. Choose **Continue with ChatGPT** for a ChatGPT plan, connect OpenRouter, or paste a key for Claude, Gemini, GPT, Grok, Muse or a gateway. For your own server, turn on **Advanced user** and enter its address under **Advanced: custom servers and cloud GPU**. A Grok plan doesn’t pay for what a Grok key uses, and a Muse Code plan’s key doesn’t work in Studio.

Some AI plans include credit for a key. Before you pay, open **Do you already pay for an AI plan?** and tick yours. Studio says what each one includes, as read on 31 December 2026, and links to the page where you claim it. In setup, Studio asks this before it offers to save a new paid key. Your answer only changes what Studio shows. It never chooses a model or an account.

Before anything from a film first goes to an AI lab, Studio asks **Send** or **Don’t Send**, once for each film. The answer stays on this Mac, so a film you hand to someone else asks them. Without a yes, everything that needs no lab still works. Change the answer under **Models** in **Settings**. A server of your own isn’t a lab.

Under **Models** in **Settings**, every job has the model it uses now and the account that pays.

- **Account for every job** starts as the first account you connect. After that, only you change it.
- **Size** starts on Medium, our pick for each job. Small and Large move every job one step down or up at the same lab. A job with a model of its own stays on it. Where a lab has no smaller or larger model, Studio says so.
- **Change…** gives one job its own account and model. **Use our pick** takes that back.

Once you’ve chosen, a job never moves from a plan to a paid key by itself. If the plan is signed out, you’re asked to sign in. A project that has started captioning keeps its captioner and reviewer when your choices change. Your own server runs one model, so other jobs sent there use the captioning model. Voices are chosen for each voice in **Cast & World**. A picture model chosen under **Models** applies to every picture screen. The Cockpit writer can be changed there while a film is open.

After upgrading from 1.3 or earlier, open **Models** before you send any work. Model choices saved by those versions aren’t carried over. Until you choose, **Account for every job** can show OpenRouter even if you used something else before. Your films, training projects and adapters open as before.

### Save the other connections for later

**Write prompts with AI** drafts shot descriptions. You’ve already written this one.

**Make and edit pictures** connects Google (Gemini), Meta (Muse), OpenAI (GPT) or xAI (Grok) for still images.

**Hugging Face · Sign in for your own files** also lets you publish reference material. Check the destination first.

### Know which key does what

Most films need one Hugging Face sign-in. A model that asks for an account needs a second approval, because that one goes to the worker and must not be able to change your files.

| Connection | What it can do | What it needs |
|---|---|---|
| **RunPod API key** | Starts and stops the computers you pay for. | The key from your email sign-in, or one you paste. |
| **Hugging Face · Sign in for your own files** | Uploads files from your Mac, creates the private datasets, makes the links a worker downloads from, and publishes. | One sign-in in your browser. It can write, so render workers never get it. A computer you rent on Secure Cloud does get it, to download and publish for you. |
| **Hugging Face · Give the worker read access** | Lets the worker download a model that asks for an account, such as LTX-2.5. | A second approval in your browser. It can only read, and it can’t open your private files. |

Studio saves credentials in macOS Keychain. When a render needs the read approval, Studio also stores that one as a secret on your RunPod account. When you rent a computer on Secure Cloud, it stores your sign-in, or the write token you pasted, there too. That copy stays after the computer is removed, until you delete it in RunPod.

If the approval doesn’t work, open **Paste a read token instead** in the same row. **Create a read token** opens Hugging Face with the right permissions filled in. Create the token there and paste it in Studio. You also need this to use a private adapter with LTX-2.5, because its worker can’t use links for adapters. Studio uses a pasted token for every render until you choose **Remove pasted token** in the same row. Your sign-ins take over after that. You can then delete the token on Hugging Face too.

The links to your private files last about an hour. If RunPod’s queue is so slow that they are about to expire, Studio takes the job out before it starts. Nothing is rendered, and you can render again.

Collaborators connect their own accounts.

[Contents](#contents)

---

**I  /  Your first scene**  ·  Chapter 06

## Render a take

### Review the cost and render

1. In *The wait*, open **Setup**. Read the shot aloud once. Does the passenger look down only after the headlights pass?
2. If Studio flags a problem, the button under it opens the step where you can fix it. Check the duration and frame shape before continuing.
3. Choose **Render…** at the bottom of the window. Check the rate and the shot details. If you see only **Render one take**, Studio is ready to make this shot. Choose **Cancel** to leave the review without starting a job.
4. To confirm the charge and start the job, choose **Render one take**. The first H3 take you send to RunPod brings up MiniMax’s **Model licence**, and so does the first H3 Image picture. Read it and choose **Accept**. If you choose **Cancel**, the job doesn’t start. Follow progress in **Compute**. When the movie arrives, open **Takes**.

While the worker starts, the job waits in a queue. Wait for the movie to finish downloading before closing the project. If you have to leave, read [Before you close Studio](#before-you-close-studio) first. If the connection drops, use **Check job** before trying another render.

You don’t have to watch. While another app is in front, Studio sends a Mac notification when a take, sequence, set of pictures, RefPack, upscale, training run or captioning run ends or needs you, and about five minutes before a rented GPU stops. macOS asks your permission when the first long job starts. A notification never names a film, project or file. Click it to go back to Studio. Studio has to be running. To turn notifications off, open **Settings** and, under **Notifications**, untick **Tell me when long work finishes or needs me**.

Leave speed and quality alone for this take. Once you have a shot with reference pictures, [Choose serverless quality](#choose-serverless-quality) explains what they change.

### Judge the action

Watch once at normal speed with sound. Does the light pass across the passenger’s face? How long before Nora looks down? If she looks away too soon, change just that action. Try *She watches the dark road for a full second. Then she lowers her eyes to the timetable.*

### Keep a take or try another

In **Takes**, click **Choose** under the movie you want to keep. The badge changes to **Chosen**. Open **Edit** to see it in the cut. If you already used the shot in your storyboard, the movie replaces the rehearsal.

For another version, return to **Setup** on *The wait*. Change one line and leave the camera and duration alone so you can tell what made the difference. To try an idea as a separate shot, select the take and click **Use these settings**. Give the copy a new name. It stays a draft until you render it.

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 07

## Build the rooftop scene

### Go back to dusk

What made Nora stop at that particular patch of glass? On the roof, she picked out one window just as its light came on. At the bus stop she sees that window go dark. Then a market stall lights up behind her.

Stay in *City Lights*. In **Production**, choose **New scene**, call it *Rooftop scene* and move it before *Night market* with **Move earlier**. The bus belongs at the end even though you staged it first.

1. Name the first shot *Skyline*. In **Setup**, describe the low sun catching the windows. Give it five seconds.
2. Choose **New shot** twice. Name the shots *Arrival* and *Railing*. Use five seconds for each. In *Railing*, describe two steel rails catching the last light.
3. In **Edit**, use **Add shot** for any missing placement. Play them in that order. Let the wide shot establish the distance before cutting in to Nora.

### Where the pictures come from

[02 · Direction](02%20Direction.zip) shows the two scenes with the pictures and references you’ll learn to add in chapters 8–12. Use it if you want to follow those screens exactly. To work in your own folder, use the [Nora picture set](Nora.zip) and follow chapter 9 to add her, two outfits and the roof.

![City Lights with Rooftop scene first and Night market second. The shots are staged but no takes have been chosen.](Images/production.png)

*Check the order here. Both scenes belong to the same production. For the ready-to-cut version, jump to [Compare takes](#compare-takes).*

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 08

## Direct the rooftop shot

### Describe the turn

*NORA7* is Nora’s short identifier. It also becomes the word you use to call up her likeness if you train an adapter, a small model that teaches the renderer her likeness. You can write the action before adding a single picture.

In *City Lights*, select *Arrival* and open **Setup**. Under **Production**, check the **16:9** frame. Check the direction in **Shot**. If you created *Arrival* yourself, enter this now, even if you haven’t added Nora yet. *NORA7 wears a black leather jacket on the rooftop. She pauses by the railing and looks back at the camera. The low sun catches the city skyline.*

![Arrival in Setup. The shot describes Nora in a black leather jacket. Soundscape and Music are below the action.](Images/setup.png)

*The reminders on the right lead back to the jacket and rooftop references in Cast & World.*

At 24 frames per second, the 124 frames of *Arrival* play for about 5.17 seconds. The first frame starts at zero, so the last one starts at 123 ÷ 24, or 5.125 seconds. That is the time shown in **Duration** for this shot.

### Write the prompt yourself or ask for a draft

Try changing the last sentence in **Shot**. What if only one window catches the sun? Any takes already on disk stay as they are.

Studio can also write for you, with the model shown for **Write shot prompts** under **Models** in **Settings**. Your provider can charge for each draft.

### What the model is given

The writer is given more than the shot: the passages of the script linked to it, the shots before and after, what its cast wears, and why you rejected earlier takes. Your own words win over all of that. The take notes anything the writer could not be given.

In the shot’s **Cast & References**, **Check shot wording** compares the shot with its neighbours, cast, wardrobe and script. If a coat is red in one shot and green in the next, it quotes both. It changes nothing.

- *You’ve staged the shot in Blockout.* Choose **Write H3 prompt** in the Blockout shot inspector. The draft describes who moves where. If you have already typed your own words in **Setup**, they stay. Choose **Use Blockout draft** above them to switch to the new draft.
- *You’re making an LTX shot.* Choose **Write LTX prompt** above the text in **Setup**.
- *You’ve written a short H3 shot yourself.* **Rewrite short shot prompts** in **Settings** decides what happens at render time. On, the model puts your words into H3’s format. Off, Studio sends them without a rewrite. H3 shots longer than 15 seconds are [always rewritten](#time-a-long-h3-performance).

If a draft replaces text you wanted to keep, press Command-Z in the editor straight away. This works with **Write LTX prompt** and with descriptions written by the captioner in Cast & World and the RefPack sheet.

To see what was sent, select the take and open **Submitted prompts**.

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 09

## Build a cast you can reuse

### Find Nora in Cast & World

Open **Cast & World**. If you see *NORA7* under **People**, select her and inspect her pictures. If you started from scratch, unzip [Nora’s pictures](Nora.zip) and create the four entries below. Skip any you already have.

1. Choose **Add…**, name the entry *NORA7*, set **Role** to **Character (human)** and choose **Save**. With **Add pictures**, select *studio.jpg*, *smiling.jpg*, *rooftop.jpg* and *window.jpg* in *Nora/images*.
2. Repeat with **Role** set to **Outfit**. Create *Leather jacket* with *rooftop.jpg*, then *Burgundy turtleneck* with *window.jpg*.
3. Choose **Add…** again. Name the **Location** *Rooftop*, save it and add *Nora/skyline.png*. This gives the roof a picture without an actor.

For your own character, include a clear front view, a three-quarter view and a full-length picture for walking shots.

![Cast & World shows NORA7 selected alongside four portraits and a request for a front view. The outfits and locations are separate entries.](Images/cast.png)

*Use Add pictures to supply the missing front view before you build Nora’s RefPack.*

### Give each look its own appearance

A character, a location, a prop or an outfit can have several *appearances*. Nora can have her hair down on the roof and cut short in the next scene and still be Nora. Each appearance has its own pictures, description and RefPack, and a shot uses the one you add to it.

1. Select *NORA7*. In *City Lights* she has one look, so the page offers just **New appearance…**. Choose it and name the look *Short hair*, for what the audience sees.
2. Now that she has two looks, the **Appearance** menu is there. Use it to switch between them. Her first look is called **Default** until you name it.
3. **Name…** renames the look you’re viewing. Switch to **Default** and call it *Long hair*.
4. Go back to *Short hair*. It starts with the same pictures and description as her first look. Change those, then build its RefPack.

![Nora’s page after adding a second look. The Appearance menu shows Short hair, with Name… and New appearance… beside it.](Images/appearances.png)

*The Appearance menu and Name… arrive with the second look. The pictures are still copies of the first until you change them.*

Locations and props can have appearances too, for a change that lasts, such as the roof before and after the fire. The film’s styles, movement clips and sounds are its own material and have no appearances.

For a smaller change to a place, such as rain on the roof or lamps lit, you don’t need another appearance or RefPack. Edit a picture of the place into the frame your shot starts from. See [Choose a starting picture](#choose-a-starting-picture).

### Keep clothes separate

Find *Leather jacket* and *Burgundy turtleneck* under **Outfits**. An outfit belongs to nobody until you put it in a scene with whoever wears it. The jacket can be on Nora in one scene and hang on the railing in the next.

The skyline is under **Places**. When adding your own place, choose **Location** and use a view without actors.

If only the jacket changes, keep Nora’s usual appearance and choose who wears it. There are two places to do that.

- *For the whole scene*, open a shot’s **Cast & References**, choose **Scene cast…**, find *Leather jacket* and set **Worn by** to *NORA7*.
- *For one shot*, select *NORA7* under **Cast & References** and change **Wears**.

If you always film Nora in a particular costume, you can also save a picture of her wearing it as a separate appearance.

### Review the source pictures

An expression sheet or turnaround can show the same person several times. Keep other people out of the picture. Studio labels pictures with several detected faces **Multiple views** and counts angles from individual portraits.

To isolate a person from a background, open the picture menu and choose **Crop picture…** or **Cut onto white…**. Compare the two versions. **Approve cutout** keeps the white background. **Use original** approves the picture as supplied. Finish the set to save your choices. Cropping changes the picture, so review it again after a crop.

For saved versions and sharing, see [Share the cast with your next film](#share-the-cast-with-your-next-film).

### Audition a voice for Nora

In **Cast & World**, choose **Voice casting…** and select *NORA7*. Try a line with two possible meanings, such as *You came back.* How does the scene change if she sounds relieved? What if she’s afraid?

1. Enter the line and language. In **Direction**, write *She’s been waiting all night. She hardly dares to raise her voice.* Choose **Save lines & direction**.
2. Use **Import…** to bring in a recording from your Mac. To hear a new reading, choose a voice, connect its provider if Studio asks and click the audition button bearing its name. Your provider can charge for each new reading, and Studio shows the most it can cost beside the button. Voices come from Gemini, OpenAI and Grok, and some run on your Mac. A Grok voice takes no written direction. Muse has no voices here.
3. Turn on **Matched level (−16 LUFS)** so a louder voice doesn’t win by accident. LUFS measures perceived loudness. Use **Auto-play** to hear saved readings in sequence. Star the voices you want to hear again for Nora.
4. Choose the voice you want for Nora. Try a second reading with different direction. On the recording you want to keep, choose **Approve performance**.

![Voice casting for NORA7. The line and direction are written under the player. Zephyr is marked as the chosen voice and its reading as the approved performance.](Images/casting-room.png)

*The reading in this example is a silent stand-in, so there is nothing to listen to.*

The voice is your casting choice. The approved performance is one particular reading. Both stay with the project. If you share Nora through a [World](#share-the-cast-with-your-next-film), your library of cast and places, her chosen voice goes with her. The auditions and the approved reading stay in this film.

Approving a reading doesn’t put it in a take. H3 and LTX make the voice and the picture together, so Nora’s voice in a finished take can differ from the reading you chose. To use the recording itself:

1. Select it and choose **Export recording & JSON…**. The sound file is the performance. The JSON file records the line, direction, provider, model, voice ID and the recording’s own identity. Keep the two together.
2. In Edit, export your scene with **Edit list for Final Cut or Resolve**.
3. Place the recording against the picture in that editor and check the lip movement.

When importing the JSON file on another Mac, choose the containing folder if Studio asks for access to the recording.

In **Settings**, set **Voice casting** to **Enabled**, **Advanced only** or **Disabled**. With **Advanced only**, turn on **Advanced user** in **Settings**. The same switch is called **Advanced** in the main window. Hiding them keeps your recordings and choices.

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 10

## Match references to the shot

### Select the references for Arrival

Open *Arrival → Cast & References*. Select *NORA7* and check **Wears**, then select *Leather jacket* to inspect its **Method**. Use **Add from Cast & World** to bring these same assets into another shot.

![Leather jacket is selected in Arrival. The right column shows its RefPack settings.](Images/shot-cast.png)

*Open asset takes you to the jacket’s pictures and RefPack settings.*

### Choose how H3 recognises each asset

The editing checkpoint contains finished practice clips. For a new render in your own project, choose **RefPack** to use pictures or clips with a description. [Work with RefPacks](#work-with-refpacks) shows how to build one and how to choose its pictures.

If you’ve trained an adapter yourself, choose **Adapter** and select its checkpoint. Check the trigger and strength. A portrait RefPack is another way to guide a new shot with your character pictures.

**Remove from shot** keeps the library asset. After removing an outfit in Blockout, assign its wearer again when you bring it back.

### Give the scene a cast

Most shots in a scene share the same people, clothes and place. Choose them once for the scene.

1. In *Arrival → Cast & References*, choose **Scene cast…**. The first time, it starts with what *Arrival* uses.
2. Pick an **Appearance** for anyone who has more than one. Under *Leather jacket*, set **Worn by** to *NORA7*. Choose **Nobody** for clothes left on a chair.
3. Choose **Save cast**. New shots in *Rooftop scene* start with it, and the jacket is already on Nora.

![Cast of Rooftop scene lists NORA7, Leather jacket and Rooftop. Worn by on the jacket is set to NORA7.](Images/scene-cast.png)

*Worn by belongs to the clothes. For a single shot, the same choice is called Wears and belongs to the person.*

Come back here when the scene changes. If Nora takes the jacket off, every shot that uses the scene’s cast follows, and one Undo puts them all back. A shot you gave its own cast changes only where it had the same person, place or outfit. Studio names any shot it left alone because its blocking or its text depends on who is in it.

In an older shot, choose **Use the scene’s cast** to bring it in. Anything only that shot has stays. To change one shot and leave the rest, use **Appearance** and **Wears** on the right.

When the next scene has the same people, open **New scene** and pick *Rooftop scene* under **Cast**. The new scene gets its own copy, so changing one scene leaves the other alone.

### Set the look for the whole film

On the production page, use **New shots start with** to set the film’s shape and style. Shots you have already set up keep theirs.

One scene can look different, such as a dream in **3D CG**. Choose its **Style** in **New scene**. In a scene you already have, set the style on a shot in **Setup**, then choose **Use for new shots in this scene**.

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 11

## Work with RefPacks

### What a RefPack does

A RefPack holds reference pictures or clips and a short description prepared for H3. It tells the model what Nora, her jacket or the roof looks like without training anything.

Build as many as you find useful. Studio encodes the material once, when you build the pack, and every shot can use the result. A large library costs a shot nothing. Only the packs you add to a shot count toward it, because the worker uses those references alongside your description each time.

### Build Nora’s first pack

This is optional and costs money. The downloads contain source pictures. The pack and render reviews below illustrate what to expect once a build finishes. Keep as many useful variations as you like. You pay to prepare each version once, then reuse it across shots and takes.

1. In **Cast & World**, select the character and review her pictures. For most shots, one clear picture at the angle you plan to film is a good start.
2. Read **RefPack text**. Describe what stays the same, such as her face and hair. Leave the action for the shot. Choose **Save text**. The pack gets your words exactly as you wrote them. If the field is empty, the captioning model writes the text when you build. **Rewrite with captioner** replaces your words only when you press it.
3. Choose **Build RefPack…** and check the cost, including the most one build can cost. Studio uses Serverless even when a training computer is available. Keep Studio open until the pack is saved. If you close it during the build, Studio asks RunPod to stop, and you can’t collect that build later.
4. Open a shot. In **Cast & References**, add the character and set **Method** to **RefPack**.

Change a picture later and the pack stays as it was built. Choose **Build new RefPack…** when you want the change. Takes you already made don’t change.

### Read the token count

Select a pack in **Cast & References** to see its count. Tokens measure how much picture information the model takes in.

Fewer tokens can help a shot fit the lower-cost graphics card and finish sooner. They don’t guarantee it. Studio also checks the number of pictures, the length and size of the shot, the words and the settings. The render review shows which computer the shot will use, so compare that before and after a change.

### One jacket, two ways to film it

Keep *NORA7* and *Leather jacket* separate if she takes it off or lends it to someone. For a close-up where she keeps it on, create a *Leather jacket* appearance of Nora using just *rooftop.jpg*. Leave the separate outfit out of that shot.

![Two example configurations for Nora. Two one-picture packs use 1,332 tokens, while one picture of Nora wearing the jacket uses 666.](Images/refpack-tokens.png)

*In this example both configurations fit the same card. A smaller input can matter when you’re near the card’s limit.*

The saving comes from using one picture. Packing the same two pictures together still counts both. For a turn, a view of the jacket from behind may be worth the extra tokens.

### Choose separate or combined views

| Choose | When |
|---|---|
| *Separate packs* for the person and the clothes | The clothes change hands, come off or appear in several scenes on different people. |
| *One picture of the person dressed* | They wear the same thing for the whole shot and you want fewer tokens. |
| *A second view* in the same pack | The shot shows a side the first picture doesn’t, such as the back of the jacket. |
| *A new appearance* | The look lasts, such as short hair or a scar, and you’ll use it again. |

A shot starts with [the scene’s cast](#give-the-scene-a-cast), including the appearance you picked there. To use another pack in one shot, change **Appearance** on that shot. To carry the packs to another film, save them to [the World](#share-the-cast-with-your-next-film).

### Pick a reference method

| Method | Use it when | What you prepare |
|---|---|---|
| RefPack | H3 will see the same person or set repeatedly. | Build once from selected references and reuse it. |
| Ingredients | You want LTX to see a cast and layout together. | Arrange and check a reference sheet for this shot. |
| Adapter | You need a learned likeness across many different shots. | Train or import a small model for the renderer you use. |

### Choose serverless quality

This is an optional return visit. Open an H3 shot. **Serverless quality** appears in **Setup**, whether or not the shot uses RefPacks.

- **Automatic** uses the lower-cost RTX 5090 whenever the shot fits in its memory. Most shots of 5 to 15 seconds do, up to 1 megapixel, with or without RefPacks and voices. Adapters, first or last frames, guides, several beats, a kept latent, **Turbo 8-step** and shots under five seconds need the RTX PRO 6000. Studio keeps your requested length and picture size.
- **Maximum quality** selects the RTX PRO 6000 and the larger version of the model. Without RefPacks, that is a different H3 model, so expect a different movie from the same words. Choose it when you want to compare a hero shot with the full model. A long or large shot can run for more than 15 minutes on that card. The review shows the most it can cost, which is well above what most takes use.

**Speed** is a separate choice. Turn on **Advanced** to see it, on the right in **Setup**. Leave **Full 30-step** selected for the ordinary take. On the RTX 5090, twelve of its later steps reuse part of the step before them, which saves about a quarter of the time. **Maximum quality** calculates every step in full. For a quick five-second comparison, try **Pika Flex 6-step**. Watch both versions with sound. The action and the ambience can change even with the same text and reference pictures.

The render review shows which computer Studio will use. For the RTX 5090 it starts with the cost and time to expect, then states the most the take can cost before Studio stops it. When a shot needs the larger one, the review says why. Keeping a take for later refinement uses the larger worker. Check the price again after changing that option. The first request on a new machine can take several extra minutes while it gets the model ready.

### Render several shots or reroll one

Sign in to Hugging Face in **Settings**. In a supported H3 shot, set **Serverless quality** to **Automatic** and choose **Render…**. What the review offers depends on the shot.

- If you see only **Render one take**, Studio is ready to make this shot, and there is nothing else to choose.
- **Through** appears when the next shot can join this one. Start on the first shot and choose the last one you want. Check the names in order and the total price before you confirm. The list stops at the first shot that needs a different setup. Studio prepares the next shot while the current one renders. Each movie appears in its own **Takes** list.
- **Reroll last take with a new seed** appears when your latest take was made this way and nothing in the shot has changed since. The seed sets the starting point for random variation. Changing it gives you a new performance with the same directions and references. You keep the original movie. If you change the words, pictures or settings, the choice goes away and the shot renders as a new take.

![Two render reviews for Arrival. On the left, Render is set to Through Railing and lists Arrival, then Railing. On the right it is set to Reroll last take with a new seed. Both show the graphics card, a time estimate and the highest rendering charge.](Images/render-review.png)

*A sequence on the left, a reroll on the right. The time estimate is for a computer that is already running. Worker startup, idle time and storage cost extra.*

If the render review shows **Allow access to the sequence and reroll model**, follow it before your first sequence or reroll. Accept the model terms with the Hugging Face account you use in Studio. If you pasted a read token that is restricted to selected repositories, add the [renderer](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-renderer-int8), the [encoder](https://huggingface.co/RationallyPrime/h3-native-qwen-encoder-nvfp4) and your private **conceptstudio-h3-cache** dataset.

Studio keeps the prepared words and pictures in that dataset, so a reroll can skip that step. [Where your work goes](#where-your-work-goes) explains what it holds.

If a sequence stops, check **Compute** for any unfinished jobs. Review the remaining shots before starting them. Preparation can incur a charge even when you stop before the movie starts.

[Contents](#contents)

---

**II  /  Cast and direction**  ·  Chapter 12

## Guide the opening and closing frames

### Choose a starting picture

In *Arrival → Staging*, select **First frame** to inspect the wide picture of Nora. **Last frame** is empty, leaving the end of the shot open. In your own project, choose **A picture** for a specific opening or **Last frame of the previous shot** for continuity.

![The first frame of Arrival shows Nora on the roof. Last frame is empty. Follow the blocking is off.](Images/staging.png)

*The first frame sets the composition. Leave the last frame empty to let the action find its own ending.*

Do you need the same roof in the rain? Choose **A picture** and pick a photograph of it, then **Make or edit with AI…**. Under **Direction**, say what changes and what stays, such as *Rain falls and the roof is wet. Keep the railing, the skyline and the camera angle.* Compare it with the original and keep it in the first frame. The take starts from that picture, and the roof’s own pictures and RefPack stay as they are. This needs an OpenAI, Gemini, xAI or Meta key, and your provider charges for each picture. Each model says how many pictures it takes and what it can’t do: Grok Imagine takes up to 5 and Muse Image up to 10, and neither uses marks you draw or makes a transparent background.

**Improve prompt…** looks at your pictures and rewrites the direction. Read it before you make a picture. **Undo rewrite** brings your words back.

### Make a starting picture with H3 Image

In **Cast & World**, choose **H3 Image…**. Describe the picture, check its **Shape** and choose **One** or **Four variations**. A new picture starts in your film’s shape. For a familiar face or outfit, select its saved visual RefPack. Leave the packs unchecked for a picture from words alone. Audio stays out. Studio can train adapters on H3 Image, but these pictures can’t use them yet.

**Improve prompt…** works here too. Choose **Review inputs and price…**. Check the RunPod Serverless charge and any private RefPack uploads before choosing **Make one picture** or **Make four pictures**. You can do this while an adapter trains. If you have a separate rented computer (pod) running for renders, stop it in **Compute** first.

Select a result and choose **Edit this one** to send a copy with new directions. The original stays in the project. **Make again…** repeats a picture with the same direction, cast and settings and new seeds. You see the price again before anything runs. Check the scene and shot, then choose **Set first frame**. Studio starts on the shot you had open. This replaces the opening guide. Rendering the video is a separate decision.

If you lose the connection, reopen the same project with the same RunPod account and check **Compute**. Choose **Collect** before sending another batch. Studio keeps the queue while pictures are waiting. After the 30-minute collection window, **Collect** still saves a complete local copy. If part of the batch never arrived, Studio marks it failed. Review a new batch separately to try again.

### Carry movement into the take

For this portrait, leave **Follow the blocking** off. To try a guided move, use **Open Blockout** to place Nora, return to **Staging** and turn on **Follow the blocking**. Preview **Pose** to check the gesture or **Layout boxes** to check position and scale.

For a camera move through a set, try **Full scene** in your own H3 project. First make a picture in the first-frame well with Sunburst or Nano Banana 3, or use a picture you already have. Check the faces, costumes and light before paying for motion. Under **Cast & References**, set each person, outfit and place to **Text only**, so their descriptions go into the prompt. Leave the last frame empty.

In **Staging**, choose **Follow the blocking → Full scene**. A five-second shot at 16:9 and 1 megapixel (1 MP) is a good first try. Full scene renders three exact sizes. If yours is different, use the button below **Guide** to switch to the nearest one. The render uses the whole rehearsal, your shot description and the opening picture you kept. Full scene supports up to 158 frames, about six and a half seconds. For longer shots, choose **Pose** or **Layout boxes**. In **Setup**, **Lower cost** and **Faster** use the same picture settings. Check the price and proposed uploads before starting.

Full scene makes silent pictures. You can also add sound to a take that already has some, which stays in the mix. In **Take review**, stop where a sound should start and choose **Add sound…**. Pick an approved voice recording, bring in your timed Blockout recordings, add your own effects or score, or place the sound of a cup touching a table. Adjust the frame and level, then **Save as new take**. You can compare the mix with the original without another GPU render. Placing a voice here leaves the actor’s mouth movement unchanged. For a visible speaker, see [Give an actor a recorded line](#give-an-actor-a-recorded-line).

To continue free, use [03 · Edit](City%20Lights.zip). If you want to render your own footage, return to **Setup**, choose **Render…** and check the cost and any proposed uploads before choosing **Render one take**.

[Contents](#contents)

---

**III  /  Editing and finishing**  ·  Chapter 13

## Compare takes

### Catch up on a project

Open [03 · Edit](City%20Lights.zip) for the supplied clips, or keep working in your film if you have rendered your own. In the checkpoint, *Skyline*, *Arrival* and *Railing* each have a chosen take. *The wait* has the Blockout movie. The two saved review notes refer to this first cut. Read them before changing it if you want to see the alternatives exactly as illustrated.

On the production home screen, **Waiting on you** lists pending decisions and failed renders. Choose **Review takes** to compare results. Once the list clears, you see your scenes. Your movies stay in **Takes**.

Open the menu beside a reminder to put it away.

- If the shot already has a chosen take, the menu offers to keep it. This hides the reminder.
- **Dismiss** hides the reminder too.
- **Remind me later** brings it back in an hour or a day.

None of these changes your cut or judges a take. They tidy the list on this Mac, and a new take can bring the shot back.

Two other buttons do more. **Choose** puts a take in the cut, everywhere that shot is used, and settles the earlier alternatives. **Approve** records your opinion and leaves the cut alone.

Look in **Cast & World** for pictures to review.

### Compare three framings of Arrival

In the unpacked *City Lights* project, open *Rooftop scene → Arrival* → **Takes**. All three clips use the same photograph. Look at how much of the skyline remains visible as the frame closes in on Nora.

![The Takes list for Arrival. Take 3 is selected in the viewer. Take 1 has the orange Chosen label. Choose and Compare in Take review sit beneath the viewer.](Images/takes.png)

*You’re looking at Take 3. The edit still plays Take 1.*

To use one take outside Studio, find it under **Delivered files** and click its name to show it in Finder.

### Choose the framing that tells the story

1. Click *Take 3*, then **Compare in Take review**. Put Take 1 on A and Take 3 on B. Choose **Side by side**.
2. Look at the space around Nora. In the wider view, where does your eye go first? In the close-up, what tells you she’s outdoors?
3. Use **Flip** to alternate between the views. Choose the wider shot if the audience still needs to see the location. After *Skyline*, you can cut straight to her expression.
4. Return to **Takes**. Select a take and click **Choose**. Check the **Chosen** label. Use **Open in scene** to see it in the cut, or **Add to scene** to place it for the first time.

If replacing the take would shorten any trims, Studio shows the affected placements. Read the changed frame ranges before selecting **Accept trims and choose**. A change of frame rate alone preserves the time of a cut.

### Say why

Under **Verdict**, choose **Approve** or **Reject**. A rejection needs a reason, such as *Her left hand melts into the railing.* Next week, that sentence tells you what to fix in the next attempt. Changed your mind? Choose **Take back**. The earlier verdicts stay in the take’s history.

A verdict doesn’t change the cut. **Choose** does that.

Each new take remembers the appearances and RefPacks it was made with. If you change Nora’s pictures later, her older takes say so. They still play and stay in the cut. Render again only if you want the new version.

### Pick the right way to try again

| You want to | Use | What you get |
|---|---|---|
| See another performance of the same shot | **Reroll last take with a new seed** in the render review | A new take in the same shot, with the same words and references. |
| Change the plan and keep the original | **Duplicate shot** in the scene list’s shortcut menu | A copy of the shot as it is planned now. |
| Go back to what made an earlier take work | **Use these settings** on that take | A new shot set up as that take was made. |
| Keep the movement and change the look | **Restyle…** on the chosen take | A draft guided by the outlines of the original movie. |
| Fix a hand, a line or a few frames | **Repair** on the take | A new take with the marked part changed. |

Duplicate, Use these settings and Restyle make drafts. Nothing is rendered until you ask. **Reroll last take with a new seed** is there only when the last take fits [the conditions in chapter 11](#render-several-shots-or-reroll-one).

### Try a different look

Choose **Restyle…** on the original H3 take. Try *cut paper with soft shadows between the layers*. **Create draft** adds a shot at the end of the scene and keeps the original in your cut.

Replace any references or words that call for the old look. Studio keeps the seed, clears both key pictures and traces each frame to guide movement. Keep the original length. To direct the movement yourself, choose **Remove edge guide** in **Staging**.

### Read the comparison

![Take 1 on the left shows Nora and the skyline. Take 3 on the right is a closer view of the same photograph. A check below Take 1 marks it as chosen.](Images/comparison.png)

*The check beneath Take 1 marks the version in the cut. The orange border on Take 3 shows which view is active.*

Press `Space` to play or pause. Step through the shared timeline with the arrow keys. At 24 fps, 12 frames last half a second. With your own moving footage, use **Cues** to compare the timing of the take with a rehearsal and **Listen** to choose the soundtrack.

### Compare two takes blind

1. With two or more saved movies, open **Take review** and choose **Blind A/B…**. Studio shuffles the takes and hides the numbers, settings, timings and costs.
2. Use **Listen** for one soundtrack at a time. Switch between *Clip A* and *Clip B* at the same instant with **Flip** or **Flip A/B**. **Replay** starts again from the beginning or the marked span.
3. Judge picture, motion, identity and sound separately. Record which clip you can use and which you prefer. You can choose a tie or neither. Choose **Save verdict**.
4. Choose **Reveal settings & costs** to lock the verdict. Compare **As made**, timings and costs. Studio keeps the pairing and verdict privately with the shot. Your chosen take and both movies stay as they were.

### Save part of a take

To keep the close-up, select Take 3 in **Take review**. Choose **Save a part…**, select the current frame, name it *Rooftop close-up* and save. Find the picture in **Cast & World** in the practice project.

For a take with sound, mark the beginning and end of a passage with `I` and `O`. Save the sound or the silent movement separately. The original take stays intact.

[Contents](#contents)

---

**III  /  Editing and finishing**  ·  Chapter 14

## Cut the scene

### Cut from Arrival to Railing

In *Rooftop scene*, open **Edit** and play the three shots in order. Watch for the moment you want to cut from Nora to the railing.

![The edit contains Skyline, Arrival and Railing. The third placement is selected and the viewer shows two rails against the distant buildings.](Images/edit.png)

*The three untrimmed shots run for 15 seconds and 12 frames. Railing is the last shot.*

Before trimming, the three shots total 372 frames. At 24 fps, *0:15.12* means 15 seconds and 12 frames, or 15½ seconds. For the screening cut, choose Take 3 of *Arrival* and trim 24 frames from its end, leaving 100 frames. If you already made the free edit, keep that trim. The scene now lasts 348 frames. Play the cut again. Does the skyline still have time to register?

### Split a take without changing the next shot

1. Pause inside the first take, away from either edge. Choose **Split** or press Command-B. The two pieces should run together without a jump.
2. While the pieces touch, select the dividing cut. Adjust its frame and choose **Move cut**. The second shot should still start at the same time.
3. Trim each piece to change its length. **Reset trim to full length** restores a placement. Under **Trim and placement options**, **Repeat** adds a placement and **Remove** takes it out of the cut. The source clip stays in the project.

### Watch a change in context

A close-up can look perfect on its own and still feel too early after the skyline. In *Rooftop scene*, open **Edit → Review cut…**. Start with **Full cut** and watch all three shots.

1. Select the note for *Arrival*. Play **In the cut** to see the current choice with a little of the action on either side.
2. Try another take from the note. Use **Replay** to watch the same moment again or **½ speed** to study the join. Return to **In the cut** to compare. You can try every version before changing the edit.
3. Choose **Accept** beside the version you want to keep. Choosing a take changes every placement of that shot. To keep the original, choose **Dismiss**. Play **Full cut** again to check the rhythm.

![Editorial review for Rooftop scene. A note on Arrival offers the take in the cut or a closer framing, with Accept, Revise and Dismiss. A second note suggests a tighter crop for Railing.](Images/review-cut.png)

*Trying an alternative plays it in place. The saved cut changes only when you choose Accept.*

If you edit the scene elsewhere, choose **Refresh cut**. Check each note labelled **Cut changed**, then choose **Acknowledge changes and re-anchor notes**. A note follows the part of the moment that survives a trim. If you cut the whole moment, the note stays marked **Cut changed**. Choose **Dismiss** when you no longer need it.

If the film has a screenplay, **Script coverage** shows how much of the scene’s script the cut plays. Passages in the cut come first, then those whose shot is planned but not in the cut, then those without a shot. Select one in the cut to play from there, or one of the others to go to it in **Screenplay**.

![Script coverage beside the Rooftop scene’s cut. Three passages play in the cut and the other lines of the scene have no shot yet.](Images/script-coverage.png)

*What the scene still needs, passage by passage.*

For a second opinion, choose **Ask assistant to review cut…**. Try *Does the cut to the railing come too soon?* **Prepare review notes** sends the first, middle and last frame of each shot to the model shown for **Review your cut** under **Models** in **Settings**. The trims, shot text, linked script, unused takes and your reasons for rejecting takes go along. A model that can hear also gets the sound of a cut up to five minutes long. Your provider can charge for the review. You decide which changes to make. For a suggested repair, choose **Review repair & price…** to inspect the area and cost before rendering.

### Give a note at the cut

For your own footage, pause on a frame and open **Director’s note**. Write any remark about the take and select **Propose changes**. Studio answers each part of it with a trim, a half-second pause, a tighter framing, a repair or drafted text for a new take. When it can’t do something, it says why. Trims, pauses and framings are free, and you compare both cuts before you apply one. A repair shows its price first. Text for a new take opens on the shot page, where **Render…** shows the price. If a note needs two repairs, use the first one, and the note goes on with the rest.

### Try an alternative safely

Press Command-Z or choose **Undo**. **Redo** restores the change. A film has one Undo for all its screens, and it is still there after you quit. The menu names the change, and a message says where it was. It also takes back what a connected AI app changed. Undo won’t bring back something you have deleted, such as a voice recording.

Studio never saves over newer words without telling you. If a connected app changes the text you are editing, Studio shows both versions. Choose **Keep the saved text** or **Use my text**.

For a finished movie, choose a delivered take for every placement.

### Follow the script through the cut

Studio reads screenplays in *Fountain*, a plain-text format most screenwriting apps can export. On **Production**, choose **Add screenplay…** and pick the file. The film gets an exact copy and Studio never writes to it.

To follow the example, choose *City Lights.fountain* in the unpacked *City Lights* folder.

1. Open **Screenplay**. Select a scene heading, choose **Link to the film…** and tick **The whole scene**. Everything under that heading now knows its scene.
2. Select a line and choose **Link to the film…** again. Tick each shot that covers it. A click on a character’s name selects what they say, and Shift-click selects several passages. The `Up` and `Down` arrows move through the script, a whole speech at a time.
3. Choose **Play what’s in the cut** to watch only those shots, trimmed as they are in the edit. The times under a shot open **Edit** at that placement.

In *City Lights*, link *EXT. ROOFTOP - DUSK* to *Rooftop scene*. Find the three *CLICK* cues in the script. Link the second, just after Nora feels the cold metal, to *Railing*. Leave the first and the library cue unlinked. To match the coverage example, link the sticking door to *Arrival* and the cold metal to *Railing*. The bus stop follows the roof in the script. The café and library are ideas for a longer film.

![City Lights in Screenplay. The second CLICK is selected and the column beside it shows Railing, its chosen take and its time in the cut. The first CLICK has no mark.](Images/screenplay.png)

*The same word can be in several places. A link belongs to the one you selected.*

A filled mark beside a passage means that a linked shot plays in the cut. A half-filled one is linked but has nothing to play there yet. No mark means nobody has linked it, which is how you find what still has to be filmed. From a shot or a selected placement in **Edit**, choose **Show in script** at the top of the window to go back to its words.

**Find in the script** steps through every match. Studio never links anything by itself, and a link changes nothing in the scene, the takes or the cut.

Select a line of dialogue to hear the voice it should have. The first time, choose who the speaker is in Cast & World, and every line of theirs finds the same character. **Play approved performance** plays what you approved in **Voice casting…**, and Studio tells you when that recording says another line.

A passage without a shot can start one. When its heading has no scene yet, choose **Create scene** first. The new scene takes its place in script order. Then choose **Plan shot** to open the shot’s Setup, or **Block shot** to stage it in Blockout. The shot starts with the action and sounds in its notes, the spoken lines on its timeline and room to say them. The passage is linked to it. The prompt and the cut stay yours to make.

If you rewrite the script, export it over the copy in the film’s *Screenplay* folder. Studio compares the two scripts and keeps each link whose passage is still in no doubt, also when its scene has moved. The rest wait in the column beside the script, each with what happened: its words changed, they are gone, or the same words are in several places. **Show** goes to where a passage may be now. Select the right one and choose **Link to selected**, or choose **Remove**. A rewrite never changes the cut.

To ask for a second opinion from another app, see [Connect an AI app](#connect-an-ai-app).

[Contents](#contents)

---

**III  /  Editing and finishing**  ·  Chapter 15

## Repair a detail or replace a set

### Repair one area in H3

Practise selecting an area on the sample framings for free, or skip to [Finish and export](#finish-and-export). The paid repair exercises need a compatible generated take.

Use a delivered 24 fps **MiniMax H3** take of *Arrival*. A repair creates another take, so you can compare the revised picture with the original before changing your edit.

1. Open **Compare in Take review**. Select the take you want to change. Mark the first and last affected frames with `I` and `O`.
2. Choose **Only the marked region → Repair region**. Draw around the area. Try *Keep the black leather lapel flat*. Feathering softens the boundary inside the rectangle.
3. Choose **Review repair…**. Check the frame range, the files Studio will send and the maximum execution charge. Choose **Send and run**. Watch the result at normal speed and compare it with the original.

### Rebuild a detail with ReFrame

A mug floats between two hands. Keep the take, mark the handoff, then choose **What to repair → ReFrame** in **Take review**. Draw a box that covers the mug’s entire path, including the handle and both sets of fingers. Describe the action you want to see. Try *He cups the base of the mug, she releases the handle and he draws it toward him.*

Choose **Review repair…** and check the price and files before sending. The worker receives the whole movie, redraws inside the box during the marked frames and returns a new movie with the original soundtrack. It re-encodes the picture. Check the first and last changed frames and watch the handoff in motion. A box that misses the handle can leave a second handle behind.

Use this on a 24 fps H3 take up to 1 MP. Mark up to 158 frames. For a moving outline, choose **Repair region** with an approved mask instead.

### Give an actor a recorded line

| What you want | Choose in Take review | Where it runs |
|---|---|---|
| Lay voice, effects or a score over a 24 fps take | **Add sound…** | On your Mac |
| Replace the soundtrack between two marks and keep every picture | **Audio only → Repair dialogue line** | RunPod |
| Redraw the speaker’s mouth using a recorded performance | **Perform line → Perform recorded line** | RunPod |

Mark one line on a 24 fps take up to 1 MP. **Perform line** works on H3 and LTX-2.5 takes. The other repairs need H3. For **Perform line**, choose a clear, nearly still face looking toward the camera. Mark up to 158 frames. Draw from cheek to cheek, just below the nose to the chin. Keep the eyes above the box. Studio sends the whole take and recording, then returns a new take with the picture re-encoded. Choose **Use an approved performance** from Voice casting or choose an uncompressed mono or stereo audio file in PCM WAV format. Check the words and the sound together. The recording starts at the first mark. A recording can be shorter than the marked range. If it’s longer, Studio says by how much so you can mark more frames or choose another.

Both line edits replace everything you hear between the marks, including music and room tone. A shorter recording ends in silence. Add the background sounds after the repair. Keep the original take for comparison. Look for the lips closing between words, especially when the actor starts speaking immediately. These controls can guide a performance but cannot guarantee a match on every syllable.

The 26-frame mug repair took about 40 seconds of execution, roughly four cents. A recorded line in a 90-frame test took 26 seconds on the first run and about five on a repeat, roughly a cent and a fraction of a cent, respectively. Worker startup and idle time cost extra. Check the current quote before sending.

### Follow a moving edge

1. Choose **Track a mask**. Draw around the area on a clear frame. Use **Protect an area** where fingers or another person cross it.
2. Follow the area through the marked range. Visit every lost frame, redraw the outline and inspect the frames on either side. Mark the area out of view when it leaves the frame.
3. If you import prepared pictures, supply one per frame and check whether white represents the part to keep or the part to change. Preview, then **Approve mask**. Select the approved mask in **Repair region** and choose **Review repair…**. Studio sends the approved frames with the source movie.

![Mask editor for Take 3 of Arrival, with the selected frame range and mask controls beside Nora.](Images/repair.png)

*Mark a short range first. Inspect the lapel where it meets the hair before approving a mask.*

### Replace the background on your Mac

For a delivered 24 fps take, approve a mask from the first frame to the last. Choose **New set…**, then **Choose a set**. Use a picture or a 24 fps movie with the same shape and at least as many frames as the take. Check which side of the mask to keep. Inspect hair, feet and moving edges at **Actual size**. The new background must already suit the lighting and shadows.

**Make take** creates a separate ProRes take with the original sound. Use standard dynamic range (SDR) footage in a standard colour space for this local operation. Compare both takes in motion before choosing one.

[Contents](#contents)

---

**III  /  Editing and finishing**  ·  Chapter 16

## Finish and export

### Choose a delivery format

Continue with your own cut or open [04 · Screening](04%20Screening.zip). The screening version has Take 3, the one-second trim and the screenplay links. Both scenes have playable clips.

Open **Edit** and play the cut from the beginning. Check the first and last frame of each placement. Listen across every join. Under **Export**, choose a delivery format.

- **One movie** gives you a single file. It is H.264 unless you pick ProRes for further finishing under **Output settings**. Check **Canvas** for the frame size of the exported movie.
- **Each shot as its own finished clip** gives you separate files if another editor wants to work shot by shot.
- **Edit list for Final Cut or Resolve** gives you a timeline and media to take into another editor. Keep the folder together. If you deliberately leave a shot unfinished, use the named, timed gap option when offered.

![Export Rooftop scene as one H.264 movie, with the output settings and folder choice.](Images/export.png)

*Check the format and number of placements. The sample clips are still photographs. The warning about missing model revisions is expected for these practice files.*

### Save a storyboard

**Save storyboard…** under **Export** makes a PDF of the cut to print or send. Each placement gets a board with its first picture, its time and length, your direction, the lines spoken in it, sound and music. A shot without a take shows its opening picture or its blocking, so you can do this before you render anything. The text in the file can be searched and copied.

### Finish only what needs it

**Upscale 2×** makes a larger picture. **Smooth motion to 48 fps** creates intermediate frames inside shots. Choose **Review placement finish…** for one pass on a trimmed shot. To finish an entire take, select it in **Takes**, choose the size and motion, then **Review finishing…**. If you choose both, Studio checks the larger movie before sending it for smoothing. The review includes both charges. Keep Studio open for the handoff.

A take you finished in **Takes** plays its finished version in Edit and in every export. **Use original take** in the placement options brings back the original for that placement. If a finish you asked for is missing, the export names the shot before you write the file.

For a review copy, try **Loudness to −16 LUFS**. LUFS measures perceived loudness across the scene. Compare the before and after readings and listen to quiet dialogue. Loudness adjustment runs on your Mac.

### Write and check the files

Choose **Export scene**. If Studio lists missing media, restore those movies or choose replacement takes. Open **Model & media provenance** and choose **Save receipt…** if you need a separate record of the sources and processing.

If anybody speaks in the scene, you can tick **Subtitles as an .srt file**. The file is saved beside the movie under the same name, so most players find it. Each clip gets its own, and an edit list has one for the whole scene. Subtitles use the lines the chosen takes were made from, and follow your trims. They are timed to the marks in Blockout, so a voice that comes in early or late will not match exactly. Watch the scene once with them on.

Click **Choose folder…** and wait for the export to finish. Then add the movie to Photos, share it or show it in Finder. Play the whole file, including the tail of the sound. Keep the production folder for revisions. It holds your shot settings and earlier takes.

### Watch and export the whole film

Choose **Play film** beside the scenes on the production page. Every scene’s cut plays in story order. Choose a scene under the player to jump to it. A scene with nothing in its cut stays out, and Studio lists it with any shot that still needs a take.

![Play film in City Lights with Rooftop scene followed by Night market.](Images/film.png)

*Watch the light on the rail give way to the bus shelter. The player reads 0:19.16 for 472 frames at 24 fps. The header rounds this to 0:20. If you trimmed differently, your time will differ.*

[Exporting a scene](#write-and-check-the-files) writes only the scene you have open. **Export film…** joins every scene that has a cut into one movie. Each scene keeps the loudness you set in Edit. The film takes the shape most of its running time has, and a scene with another shape gets black bars. When the file is ready, choose **Add to Photos**, **Share…** or **Show in Finder**. To put the film on YouTube, upload the H.264 file there.

[Contents](#contents)

---

**IV  /  Advanced rendering and costs**  ·  Chapter 17

## Manage cost and storage

### Pay for one job or rent a machine?

**Serverless** is how Studio renders a take. Choose **Render…** and submit from the review. RunPod starts workers when needed and scales them down after idle time. RunPod handles shutdown for you. A request to stop one job still needs confirmation.

Studio keeps your Mac awake while a serverless take renders. Closing the lid can still put it to sleep. If you need to quit, read [Before you close Studio](#before-you-close-studio).

You can render while an adapter trains on its own rented GPU. You can also choose **Start training** while a Serverless sequence runs. Studio renders one shot at a time and can prepare the next shot in parallel.

A **pod** is a rented cloud computer. Studio uses one for adapter training. **Render…** and **Retry…** use Serverless even if a rental is open. Each has its own charges. A render does not extend the training computer’s idle timer. In **Compute**, check any older rental for unfinished work and stop it when your files are safe.

Small pictures and clips can go directly to the worker. For local adapters and larger files, Studio shows what it needs to put in your private Hugging Face dataset. You can cancel before uploading. Files stay there for reuse. The worker gets a link to each file it needs. A timed guide uses the frames and sound you chose in Staging.

For **Direct a reveal**, choose **Review two takes on Serverless…**. Check the frame where each version first shows the actor and the price for both. Studio checks the first movie before requesting the second. If Studio closes, it can collect the job you already sent. Review any remaining take before spending more.

If you use Cockpit under Advanced, look for **RunPod Serverless**. Write your own shot prompts or choose **Prepare prompts…**, read the result and choose **Use these prompts**. Choose **Review render…** to check the files and price. When you use a RefPack, Studio uses your reference notes or prepares them from the pack on your Mac. Keep the project’s saved run if you want to reroll a shot, enhance it or assemble it later. For a connection to a ComfyUI server you run yourself, choose **Use my ComfyUI…**. There, the OpenRouter model under the scene box sets which model writes the prompts. It starts on Grok 4.7. Choose **List models** if no list appears, pick another, or choose **Other model…** to type one in. With a film open, you can also change it under **Models** in **Settings**. The project remembers your choice.

![In this example, a training job is running and the first take of Arrival is complete. The rental estimate is $2.14 against a $5.00 limit.](Images/compute.png)

*In this simulation, the running rental is estimated at $2.14. This month shows $0.18 for Take 1 of Arrival.*

### Worker places

RunPod limits how many workers all the queues on your account may have between them. Studio keeps a queue for each kind of job, so a new account can fill up. When a job needs a place and none is free, Studio sets one of its own idle queues to no workers, starting with the one used longest ago. That queue gets a place again the next time it’s needed. Studio never changes a queue it didn’t make. If none of its queues is idle, it says so and sends nothing. Wait for a running job to finish, or lower Max Workers on another queue at RunPod.

### Why can two five-second shots cost different amounts?

Imagine two versions of *Arrival*. For a close-up you give Studio a portrait of Nora. For a wider shot you also include pictures of her jacket and the rooftop. Both takes last five seconds, but the extra pictures can make the second take slower and more expensive.

A RefPack saves you from preparing the pictures again. Reading them can still take more memory than making the movie. Choose views that tell Studio something new. If Nora turns away, a back view of the jacket helps more than a second copy of the same portrait.

For a serverless take, you don’t need to pick a graphics card. Check the estimate before you render. A longer take or a larger frame can need a bigger machine even with the same references.

### Check your production costs

With your production open, go to **Compute**. Under **Jobs**, choose **Production costs…**. Find *Arrival* in the report. If you rendered three takes and used one twice in the cut, the report still counts three renders. Look for **Chosen** beside the take you used.

The total adds up the estimates Studio has recorded. **Unknown** means Studio has no price for that job. Check your provider’s bill for the full charge, including startup, idle time and storage.

### Before you close Studio

Studio asks what to do when you quit with work running. The right answer depends on the work.

| What is running | What to do |
|---|---|
| A submitted movie render with a job ID | You can choose **Leave and check RunPod**. Open Studio again soon, with the same RunPod account and the project folder in place. It collects the movie by itself. RunPod keeps a result for only 30 minutes after it finishes. If the take isn’t there, open **Compute** and choose **Check job** or **Collect**. |
| H3 preparation before the movie starts | Reopen promptly with the same RunPod and Hugging Face accounts. Studio checks for the completed preparation and saves it in the private cache for reuse. Preparation alone produces no movie. Review the shot again to start the paid render. |
| A render with no job ID | Don’t send it again yet. RunPod may have accepted the job and may still charge for it, even though the reply never reached you. Check the queue in the RunPod account you used. Studio can’t collect a job it can’t identify. |
| A RefPack build | Keep Studio open until the pack is saved. Closing asks RunPod to stop, and the build can’t be collected later. You may still be charged for the time it ran. |
| A rented GPU | Read [Before stopping a rental](#before-stopping-a-rental). Check that the movie and anything else you need are on your Mac first. Then check that RunPod shows the machine as stopped. |

If you’re rendering while an adapter trains, **Leave both running** keeps the two going.

### Where your work goes

Your film lives on your Mac. Studio can use four places on Hugging Face, and each has its own purpose.

| Place | What it holds | Can you delete it? |
|---|---|---|
| The project folder on your Mac | The cut, shots, takes, verdicts, cast and voice recordings. When you move it, bring any linked originals and adapter files too. | No. This is the film. |
| **conceptstudio-refpacks**, private | RefPacks built on this Mac that a worker needs to read. | Keep it while you use those packs. This is your reference library online. |
| **conceptstudio-h3-cache**, private | Prepared words and pictures from recent renders, which can show details of both. | Yes, once your renders have finished. Studio prepares a shot again when it needs to. |
| `conceptstudio-takes`, private | Local adapters and large inputs you agree to upload for a render, repair or finish. | Wait for the jobs to finish. Keep the files for retries or when you need to use the same inputs again. |
| A World you publish | The characters, places and artifacts you chose to share, with pictures, RefPacks and chosen voices. | Only if nobody else uses it. Films keep their own copies. |

The render review names the dataset before anything is uploaded. Your Hugging Face sign-in needs access to the private datasets that the take uses.

### Before stopping a rental

The spending clock starts when the rental begins, including startup. The idle clock starts when the computer first answers Studio. Keeping a computer running while idle does not cancel its spending limit.

On Secure Cloud, check that the computer’s own spending guard is active before closing your Mac. On Community Cloud, leave Studio open and your Mac awake and online so it can request a stop when you reach your spending or idle limit. Either way, RunPod stops the computer at the time shown on the rental, even with Studio closed. Studio moves that time later while it can see work that needs it, but never past your spending limit. If the connection drops, check the rental directly in RunPod.

The stop time depends on the work. A training run gets the time Studio estimates for it, with half as much again to spare, and Studio corrects it once the run shows its real speed. Captioning and waiting get two hours, and pictures or clips that the computer finishes by itself get four. Studio keeps the two and four hours ahead while it’s open. With **Keep this cloud GPU running while idle**, only your spending limit ends the rental.

1. Check **Compute** for running work and pending downloads. For a render, open the take on your Mac and confirm the movie plays. Save any work you produced outside Studio separately.
2. Read the storage description on the rental. Older render rentals can have temporary disk space. Stopping erases anything left only on that machine. If you trained an adapter, [check the saved checkpoint](#bring-the-result-home) first. Retained storage can still cost money after a stop.
3. Choose **Stop pod…** in the rental controls and confirm. Check that the provider shows the machine as stopped. In **Compute**, **Stop pod now** and **Stop everything** also cancel waiting work. When a training pod runs beside serverless renders, **Stop training pod** stops only the pod and leaves the renders running. Review the full list before confirming.

**Production costs…** tracks spending by shot, including failed attempts. The rental limit applies to the current machine. Check the provider’s bill for the final amount, including startup and idle time.

[Contents](#contents)

---

**IV  /  Advanced rendering and costs**  ·  Chapter 18

## Direct a more demanding shot

### Time a long H3 performance

H3 makes a shot longer than 15 seconds in overlapping sections, and each section needs its own text. Studio always asks a model to write them, even with **Rewrite short shot prompts** turned off. Connect it before you start.

1. Open **Settings** and, under **Models**, check that **Write shot prompts** uses an account that is connected and working.
2. Set **Duration** and write the whole performance in **Shot**, in the order it happens.
3. Open **What each window sees** in **Setup**. A window is one section. The list shows the frames it covers and which references it carries. Neighbouring windows can share references across the overlap.
4. After the render, open **Submitted prompts** on the take. Read what each section was told to do before you judge the performance.

Name a character, outfit or place in the part of the shot where it matters. A reference you never mention can be carried through every window.

### Edit or continue another clip

When a shot changes a source clip or picks up where it ended, H3 also needs to be told who is in the clip, what happens in it and what must stay the same. Studio doesn’t guess at these. Do one of the following.

- Let a model write them. For a short shot, turn on **Rewrite short shot prompts** in **Settings**.
- Write all six H3 sections yourself in the shot text. Studio then sends your words.

If neither is in place, Studio stops before the render and tells you. Check the result in **Submitted prompts**.

### Adjust the timing

Turn on **Advanced**. The frame controls move to **Generation** on the right, alongside **Megapixels** and **Speed**. In **Setup**, the **New shots** menu on the left sets the default render model. **Render model** on the right changes the selected shot. For a long H3 take, check where the sections overlap. Look at Nora’s jacket, stride and sound on either side of the join.

Under **Beat cues for the prompt writer**, set a beat where you want the action to change. The writing model uses your timing as direction. Check the delivered frame before relying on an exact cue. To place a picture, movement or sound at a specific frame, use a timed guide in a single-section shot. It renders on Serverless like any other take.

To check the wardrobe before a long H3 shot, choose **Make a 5s screen test draft** in **Setup**. Review the shorter shot’s cast and clothing. Under **Speed**, match the preset to the H3 model you selected before comparing takes.

### Keep a source for refinement

In the serverless H3 review, select **Keep the latent for later refinement** to download the working data with the movie. Preserve both files together. In **Takes**, select the completed original, then **Review H3 latent refinement**. Check the new size and the rate before submitting this separate job.

### Time a longer LTX shot

In **Setup**, choose **LTX-2.5** under **Render model**. For a slow walk to the railing, try 20 seconds in **Duration**. Give Nora a reason to pause halfway through. Watch for the pause and listen for the moment her footsteps stop.

At 24 frames per second, Studio adjusts LTX timing in steps of eight frames, or a third of a second. A 20-second setting gives you 481 frames, including the opening frame. The longest LTX shot spans 41⅓ seconds (993 frames). For a longer scene, plan a cut where the action pauses.

### Enlarge a selected LTX draft

Make a new shot and turn on **Advanced**. In **Setup**, set **Render model** to **LTX-2.5** and choose **Draft**. Use text alone or add a first picture. Set **Last frame** to **None**.

Render the draft with **Render…**. In **Takes**, select the completed 24 fps draft and choose **Pixel 2×**. Check access to the Pixel Spatial Upscaler adapter, then choose **Review Pixel 2× on RunPod…**. Check the source, proposed size and price before **Send and run**. The new take doubles both dimensions and keeps the original sound. You can still compare it with the draft.

### Continue the shot in Blender

**Export shot for Blender…** in Blockout’s export area saves the selected shot as a folder and shows it in Finder. In Blender’s Scripting workspace, open set-up-in-blender.py from that folder and run it. The shot opens as a new scene and leaves the rest of the Blender file alone.

The scene has the set, everyone in it by name, the camera with its lens and framing, and the shot’s length at 24 frames a second. Movement is keyed on every frame, so you can change it. Marks, dialogue and guide frames become timeline markers, and scratch recordings play with the picture. For a stationary camera, Blender also imports the plate, the background image behind the action. Changes made in Blender do not come back to Blockout yet.

### Share the cast with your next film

Every film belongs to a *World*, which holds its characters, places and artifacts. Studio makes one with the film and gives it the film’s name. You can ignore it until you want the same cast in another film.

1. In *City Lights*, open **Cast & World** and choose **Save to** followed by the film’s name. Name the World, select what to share and choose **Save**.
2. In the sequel, open **Cast & World**, choose **Use another World…** and pick it. The film moves to that World. Nora arrives with her appearances, pictures, RefPacks and chosen voice. Characters the film already has stay as they are, even one with the same name.
3. When you change Nora in one film, choose **Save to** followed by the World’s name. Select what to save and write what changed. This makes a new version. The film’s style can go with it. Another film then starts its new shots with that style, unless it has chosen its own.
4. The other film keeps the version it has until you choose **Update from** in that film. If you changed Nora in both, that film keeps its own Nora and tells you.

**Earlier versions…** lists every version saved on this Mac. Choose **Use** to go back to one. Only the film you’re in moves. Your finished takes stay as they are. **Undo changes** replaces your changes to one entry with the World’s copy.

![Versions of City Lights lists three saved versions with their notes. The newest is marked In this film and the others have Use. NORA7 is listed under Changed in this film with Undo changes.](Images/world-versions.png)

*The note you write when you save is what you’ll look for here. Nora has a change that hasn’t been saved to the World yet.*

To work with someone else, or on another Mac, keep the World in a private dataset on Hugging Face. Connect your account in Settings first.

1. In the film where you changed the cast, use **Save to** followed by the World’s name first. Then choose **Publish…** and check the dataset’s name, such as *your-account/City-Lights*. This sends the version you saved last. If **Publish…** isn’t there, that version has already been sent. The characters, places and artifacts go up with their reference pictures, RefPacks, imported adapters and chosen voices. Everyone who can open the dataset can see those pictures, so ask the people in them first.
2. On the other Mac, choose **Download a World…** and write the same name, with the account. Then choose **Use another World…** in a new film to bring the cast in. If you moved a film there instead, choose **Download** followed by its World’s name to fetch the exact version the film uses.
3. **Check for changes…** adds a newer version to this Mac. Your films keep theirs until you update them.

If someone else published in the meantime, nothing is overwritten. Choose **Open a pull request** and merge both changes on Hugging Face. Then come back, choose **Check for changes…** to fetch the merged version, and **Update from** in each film that should have it.

Voice auditions, scripts, scenes and takes never leave the film. Each film holds its own copy of what it uses, so you can still move or back up its folder by itself.

[Contents](#contents)

---

**IV  /  Advanced rendering and costs**  ·  Chapter 19

## Try the same scene with Ingredients

### Make a separate LTX test

Choose **New shot** and name it *Rooftop test*. Turn on **Advanced**. Under **Generation** on the right of **Setup**, set **Render model** to **LTX-2.5**. This changes only the test. Leave **New shots** as it is to keep the project default. Set the duration to at least five seconds, turn **Draft** off and set both frame sources to **None**. Leave out timed guides so the sheet determines the composition. Add Nora, the jacket and the roof in **Cast & References** and choose **Text only** for each.

### Build the sheet

In **Cast & References**, select **Assemble reference sheet**. Add pictures of Nora, the jacket and the roof. Reorder and crop the panels. Give the face enough room to read. Check who wears the jacket, select the draft preview and choose **Approve sheet**. Approve an updated sheet after changing its canvas or sources.

### Choose the render route

For a standard clip guided by text or key pictures, choose **Render…**. For a shot guided by the approved sheet, turn on **Advanced** and open **Setup → Render with Ingredients**.

1. Under **What the sheet shows**, describe each panel by position. In **What happens in the shot**, describe the performance. For example, *Nora crosses to the railing and looks down at the street.*
2. Choose **Model files** and check access to the LTX model and the Ingredients adapter. Each has its own Hugging Face access page.
3. Choose **Review Ingredients on RunPod…**. Check the approved sheet, model and price before **Send and run**. Compare the result with *Arrival*. Check whether the framing, jacket and skyline match your intentions.

[Contents](#contents)

---

**V  /  Adapter training**  ·  Chapter 20

## Train an adapter

An **adapter**, often called a LoRA, teaches a model a recurring subject or behaviour from examples. For one shot, start with pictures or a RefPack. Training makes more sense when you need Nora to look recognisable in many places, poses and costumes.

### Build the examples

Keep your *City Lights* folder. Studio stores training in a separate adapter folder. [Nora’s picture set](Nora.zip) contains the same 24 portraits as the built-in demo under *Nora/images*. Use that subfolder alone for training. The skyline alongside it is a set reference. You can inspect the demo and return to your film without training anything.

1. Choose **File → Try the demo** to inspect Nora’s 24 photographs. For your own project, choose **Train an adapter…** on the opening screen or **File → New adapter** and save it in a separate folder.
2. In **Images**, compare the subjects, angles and settings. For your own material, use **Choose images or clips…** or **Import folder**. Vary the clothes and setting so the model can distinguish the person from the outfit.

![Images shows 24 included, none excluded and one warning. The Include in training box on eyes-closed.jpg is still ticked.](Images/images.png)

*All 24 pictures are included. The warning on eyes-closed.jpg asks you to check face visibility. Keep the picture if the face is clear and you want that expression.*

3. Inspect duplicates, blur and unwanted text. Select a picture and use **Include in training** to decide whether to keep it in this batch. Check the selected frame range on video clips. **Ask for dataset advice** names the pictures it means, with **Exclude** and **Crop…** beside each. Nothing changes until you press one.
4. In **Concepts**, define the recurring subject and its trigger word. You’ll use the trigger, *NORA7*, to call up Nora in a shot. **Draft boundary with AI** looks at up to eight of your training pictures. Check what it writes.

### Crop for the feature you want to teach

For a portrait, keep the hairline and chin. Include the back of Nora’s head if you plan to follow her up the stairs. Keep full-length views for the walk across the roof. In **Images**, open the picture menu and choose **Edit photo, crop, and colour**. Select **Suggest person crop**, then drag the edges to adjust the framing.

![Three-quarter portrait in the photo editor. A crop box surrounds the face and upper body. Whole image and Suggest person crop are available beside the preview.](Images/crop.png)

*Check the outline before choosing Apply photo edits. Whole image restores the full framing.*

For **Training → Pair photographs… → Prop action**, give the trainer a person, the object and a separate picture showing the intended result. Describe the action. Reserve examples you have kept out of training for judging the result.

### Check who appears

In **Mapping**, confirm which subjects appear in each sample. **Not sure** sets a doubtful sample aside. Check group portraits individually, particularly when faces overlap. Style-only and movement-only projects can skip this step because the concept applies throughout.

Face matching can run on the Mac. A request to a hosted captioning or review model sends the selected material to that service. Check your provider and image permissions before starting a batch.

[Contents](#contents)

---

**V  /  Adapter training**  ·  Chapter 21

## Caption, train and keep the result

### Review a small batch first

Choose **File → Try the demo**. Open **Captioning**, read **How captions are written** and choose **Start captioning**. Then open **Review** to work through the 24 examples.

![Captioning in the demo project, with Start captioning on the left and How captions are written on the right.](Images/captions.png)

*The demo lets you practise the captioning and review steps with a set of 24 pictures.*

### Write captions for your own project

Open your training project from the opening screen or **File → Open project…**. In **Captioning**, select the account and model. They don’t change the models for your other jobs, and once captioning starts the project keeps them. Check the instructions for the description, then choose **Start captioning**. An optional reviewer can make a second provider request for each sample.

Check **Caption format** too. A new project starts with *H3 · still-image captions*, for training on pictures for a film. Clips need *H3 · video captions*. The choices follow the model you plan to train, because each one learns from a different style of caption. **Adapter is for** asks whether you want the adapter for a film or for still pictures. Answer it before you caption, and the format follows while the project has no captions.

Describe what changes from picture to picture. If the trigger means Nora, the clothes, the room and the light belong in the caption. That tells the model that they can change. Leave out the features that make her Nora, such as the shape of her face. Her name stands for those.

### Read a caption for a picture

This is how the portrait by the window could be captioned with *H3 Image · image captions*, the format for training the image model.

> A portrait photograph of NORA7, a woman, framed from the chest up at eye level, standing just left of centre beside a tall white window. Her body is turned to the left while her face turns back to the camera. She smiles with closed lips and looks into the lens. She wears a chunky burgundy turtleneck and a small dark stud earring. Behind her, wooden shelves hold books and potted plants, all softly out of focus. Daylight comes through the window from the left, lighting one side of her face and leaving the room behind her dim. The image contains no text, letters or numbers.

It names the trigger once, then covers the framing, the pose, the clothes, the room and the light. If a picture shows a shop sign, describe how it looks, such as *white block lettering on a green sign*, and leave out what it says. To train H3 video on pictures, choose *H3 · still-image captions* instead.

### Caption a clip from a contact sheet

Claude, GPT and Grok models get a *contact sheet* in place of the clip, whether you use a key or a ChatGPT plan. So does every model on the Vercel AI Gateway. It’s a grid of still frames taken at intervals. The model can see who is in the frame, how the pose and camera change from one picture to the next, and roughly when. It can miss a quick gesture between two frames.

It can’t hear anything. The sheet doesn’t show whether anybody spoke, what they said or whether the clip was silent. If your clip has sound, play it and add the words and sounds yourself in **Review**. Correct any caption that calls it silent. Gemini takes the clip itself, with its sound. Muse Spark, our pick for Muse, takes the clip but doesn’t hear it, so add the sounds yourself. **Models** says when the model for a job won’t see or hear a clip.

Here is a caption in *H3 · video captions* for an imagined five-second clip, checked against nine frames. The file has no audio track, so *N/A* is right for both kinds of sound.

> integrated_multimodal_description: [Shot 1] A medium-wide shot of NORA7, a woman in a black leather jacket, on a flat rooftop with a steel railing and a city skyline behind her. She starts at the left of the frame and walks toward the railing as the camera holds still. She stops beside it, puts one hand on the top rail and turns her face toward the skyline. Low sunlight comes from the right.
>
> overall_soundscape: N/A
>
> non_diegetic_music: N/A

The nine frames support the walk, the stop and the turn, because each shows a new position. They don’t show how many steps she took or the exact moment she turned, so the caption doesn’t say. If the file had sound, *N/A* would be a guess.

### Review captions beside their pictures

In **Review**, check each caption, edit the wording and click **Save caption**. Choose **Re-caption…** to ask again, with a note such as *stop mentioning the earring*, for one picture or many. A caption you edited by hand is kept unless you choose to replace it. Choose **Mark final** to protect a caption from later model runs. **Not final** shows the remaining captions. Click a picture, then use the arrow keys to move to the one before or after.

![The review shows 19 final captions and three excluded pictures in a set of 24. A portrait of Nora in a burgundy turtleneck is open.](Images/review.png)

*Three of 24 pictures are excluded. Of the 21 left in training, 19 have final captions.*

### Run the training job

Turning on **Adult content** sets both the dataset and the trained model to private. You can change them separately in **Publish** and **Training**. Check both before sharing. If you edited the job file by hand, review any saved public destinations first.

1. In **Publish**, choose **Check training data**. Training uploads your pictures from this Mac straight to the computer you rent, so you don’t need a Hugging Face account or a published dataset. To publish one anyway, sign in to Hugging Face and set **Training reads your pictures from** to **A dataset you publish to Hugging Face**. The choice isn’t offered for Community Cloud, which never gets your sign-in. Then check the destination and visibility.
2. In **GPU pods**, answer **What is this adapter for?** *A film* trains MiniMax H3, and *Still pictures* trains MiniMax H3 Image. Studio’s own pictures can’t use an H3 Image adapter yet. You can also choose a model yourself under **Training model**. Nothing is chosen for you, so renting and starting wait until you have answered or chosen. A project from an earlier version asks once. Then read what has been checked for the model, how much GPU memory it needs and what the cheapest GPU that fits costs now.
3. Choose a computer. **Refresh prices and availability** updates the list. Check the storage choice, **Spending limit (USD)** and **Stops by itself**, which shows when RunPod stops the computer at the latest and the most it can cost by then. RunPod keeps that time, even with Studio closed or your Mac asleep. The time includes half as much again to spare, and Studio warns you if your limit may not cover the run. Clips train much more slowly than pictures, so the time grows with the number of clips and their length. Nobody has timed H3 Image training, or MiniMax H3 on a set of only clips or on clips longer than 124 frames, about five seconds, so for those Studio makes a careful guess. If the run turns out slower than that, Studio must be open and your Mac awake to move the time later. It never moves it past your limit. Choose **Rent cloud GPU** when ready.
4. In **Training**, check the recipe, dataset and model. Select **Start training**. Nothing is uploaded and training doesn’t start until RunPod has confirmed a stop time that covers the run. In **Monitor**, watch progress and compare sample images when the recipe provides them.
5. A **checkpoint** is a saved stage of training. Protect a promising one before older checkpoints are removed. Compare it with the unmodified model using the same prompt and seed.

### Bring the result home

On a training rental with temporary storage, Studio saves checkpoints to your Mac or publishes them to your chosen Hub repository as training progresses. Keep Studio open and the original project available. Saving to your Mac also needs the Mac awake. Stopping this rental erases what has not been saved. Check the name of the latest saved checkpoint before stopping the rental.

For the finished adapter, choose **Save trained model to this Mac** or publish to your intended Hub repository. Check the saved files before stopping. Saving a copy lets you start on a different machine next time.

If publication is still waiting when you reopen Studio, reconnect the account used for the run and check the destination. A run keeps the repository and privacy setting you chose when you started it. Keep a local copy until you can see the model in that repository.

### Repeat a run or resume training

In **Saved runs**, choose **Use these settings for a new run** to start a new run from the recorded settings and dataset revision. If you edited the examples since then, choose **Use this project’s current dataset instead** to include those changes.

To carry on from a saved training state, start with **Find saved checkpoints** on the original storage. Under **Continue this run**, set **Continue to total steps** to the new total, including the steps already completed. Check the budget before you choose **Continue training this run**. A downloaded adapter lets you use what the model learned. Resuming also needs the trainer’s saved state.

### Put the character in your film

Keep the film open while you train. When a video model has finished, choose **Use in** followed by the film’s name under **Your trained model**.

1. For a published model, Studio opens its repository and suggests the final file. Choose **Inspect file**. Studio downloads the file and checks it.
2. Under **Asset**, pick the character or create a new one. Then choose **Import**. A model saved only on this Mac needs just the character and **Use model**.
3. Add the character to a shot. In **Cast & References**, set **Method** to **Adapter** if the character also has a RefPack.

A finished H3 Image run has no **Use in** button yet. Studio says that its pictures can’t use the adapter.

A character that is already linked to the training project offers its published runs there too. Choose **Get** followed by the repository’s name.

Older results are in **Adapter library**. Check the checkpoint, trigger and strength. For a blind comparison, use matching scenes with the adapter switched off and on. Score the pictures before revealing which is which.

[Contents](#contents)

---

**V  /  Adapter training**  ·  Chapter 22

## Import and compare adapters

### Match an adapter to its model

An adapter works only with the model it was trained on. When you import one, Studio reads its base model from the file or its Hugging Face page. In a shot or a picture, Studio refuses an adapter trained for a different model. You can import an H3 Image adapter, but Studio’s pictures can’t use it yet. The import sheet says so, and **Cast & World** shows *Adapter can’t be used yet* for a character who has only that one.

### Use an LTX identity in another shot

Reopen the same *City Lights* folder from the opening screen or **File → Open project…**. If you skipped ahead, use [04 · Screening](04%20Screening.zip). The download contains no trained weights.

An identity adapter can carry Nora’s appearance across scenes. A useful test is to change her clothes, the light and the camera angle. Check whether you still recognise her without relying on the burgundy turtleneck.

1. In **Cast & World**, choose **Import from Hugging Face**. Paste the repository or file link and select **Find files**.
2. Set **Import as** to **Adapter**. Pick the file, select **Inspect file** and choose *NORA7* under **Asset**.
3. Check **Trained for** against the training record. Use an LTX-2.5 identity adapter for this test. Enter its **Trigger phrase (optional)** and choose **Import**.
4. Make a fresh shot and turn on **Advanced**. In **Setup**, set **Render model** to **LTX-2.5**. Under **Cast & References**, add Nora, set **Method** to **Adapter** and select the imported model. Use the trigger in the shot text. For the standard serverless test, use one identity adapter and choose **Render…**.

### Compare identity clips without seeing their labels

For a completed LTX-2.5 training run, open **Monitor → Generated results**. Select the run and choose **Held-out LTX identity review**. Held-out pictures are examples you reserved for judging and kept out of training.

1. Add the reserved portraits. Supply two descriptions of the same shot, one with the trigger and one without. Choose matching seeds and a clip length.
2. Choose **Freeze matched comparison plan**. Make the listed clips with the adapter off, with it on and with the trigger omitted. Use **Attach clip…** to bring the results into the review.
3. For each group, pick the closest likeness, **Tie** or **None**. Add notes, then choose **Save human verdict** and **Reveal treatments**. If Nora appears even without the trigger, try a scene with a different person before relying on the adapter for a group shot.

### Test an outfit or prop

In **Training**, choose **Blind exam on unseen pairs…** for a saved fitting checkpoint. Add the person and item pictures, the pose and the prompt. Keep a photograph of the real result for judging only.

Choose **Freeze blind exam plan** and **Review & quote Ref2VA pair**. Check the Serverless price for both takes before rendering. The judging photo stays on your Mac. If you already have one take, review the cost of the remaining one. Score the two versions in motion. Look for slipping seams, changing buttons and hands passing through fabric. Record your preference for each pair, then choose **Reveal and tally**.

[Contents](#contents)

---

**VI  /  Reference**  ·  Chapter 23

## Connect an AI app

### Let an AI app set Studio up

Give an AI app on this Mac the [setup page](https://github.com/RationallyPrime/concept-studio/blob/main/plugins/conceptstudio/skills/conceptstudio/SKILL.md) and say *Set up ConceptStudio for me*. It can install Studio, connect itself, tell you what is still missing and walk you through it. You still accept the terms, type the code RunPod emails you, sign in to Hugging Face, add money and accept licences. Never give an AI app a password, a key or a code.

The app has to run on this Mac, such as Claude, ChatGPT, Codex, Antigravity, Grok Build or Muse Code. A website or phone app can’t reach Studio.

### What the connector can see

MCP means Model Context Protocol. It gives an AI app a way to ask Studio for information or an edit. The connection runs on this Mac. The AI provider can receive what its app reads. Check that you can share the material in your recent productions and training sets before enabling it.

### Edit with an AI app

Ask a compatible AI app to read your film, rewrite a shot or a Cast & World description, link screenplay lines to shots, choose a take, trim the cut or export. It can also read and rewrite the captions of a training set. It works on films and training sets you have opened in Studio. It can search them the way the search box does.

An app reads the whole film or one part of it, looks at still frames, and saves against the version it read. If you have changed something since, nothing is saved and it is told what is there now. It can’t change a caption you edited by hand or marked final.

### Let an AI app spend money

An AI app can start paid work in the film that is open in Studio: a take, a RefPack, a picture, a voice line or a training run. It first asks you for an amount to spend on one task. The request appears at the top of the Studio window. Nothing is spent until you choose **Approve**, and no AI app can approve or raise an amount.

Before each job, Studio holds back the most that job could cost. When the job ends, its estimated cost takes the place of that amount. A job that no longer fits is refused. Retries come out of the same amount. If a job needs RefPacks that exist only on this Mac, Studio first uploads them to your private Hugging Face dataset, as it does when you render. Open the budget at the top of the window to see each job and what it cost, or to choose **End budget**. Ending a budget starts no more jobs. To stop one that is running, use **Compute**.

You still accept licences, sign in to accounts and decide whether a film may go to a lab. If a job needs one of these, it stops and Studio shows you the question. To train, have the training set open in Studio. Studio then rents the GPU with the held amount as its spending limit, and the budget is settled once RunPod confirms that the GPU has stopped.

The costs are estimates. RunPod bills by the hour, and starting a GPU and its idle time cost extra. Words written by a language model, such as a take’s name, go to the account you chose for them and are not counted.

### Set up a local connection

1. Open **Settings** and scroll to **Connect an AI app**.
2. For Claude, choose **Add to Claude…** and approve the installation there.
3. For another app, open its settings for local MCP servers. Choose *STDIO* (standard input and output). This local connection starts Studio’s connector with the **Command** and **Argument** shown in Studio. The [setup page](#let-an-ai-app-set-studio-up) has the one command for each app, and plugins for some.

### Check the connection on City Lights

Unpack a fresh copy of [03 · Edit](City%20Lights.zip) in a separate folder and open it in Studio. The timing below assumes the original, untrimmed scene. Ask “List the films you can open. In City Lights, compare the pictures from Takes 1 and 3 of Arrival. Leave the cut untouched.” If several copies appear, check the last-opened time before asking for changes.

Then ask “Preview a trim of 24 frames from the end of Arrival. Tell me the new duration without saving.” The preview should take the original cut from 372 to 348 frames. Ask the app to save only after checking its answer. With **Edit** open, the cut changes while you watch, and **Undo** takes it back. The Edit menu names the change first, and it works from any screen of the film.

The AI app sees still frames without sound. Watch a take yourself before trusting its opinion of a movement or a line. Its film changes are saved at once and **Undo** takes them back. A caption it rewrites has no Undo, and it can’t change one you have edited by hand or marked final. What it reads, including your script, captions and pictures, is sent to the company behind that app.

### If it doesn’t connect

- *Film missing.* Open the unpacked production in Studio, then ask for the film list again. An adapter folder is a separate kind of project.
- *Tools missing.* Confirm that the AI app supports local STDIO servers. Copy the executable path into Command and put only `mcp` in Argument. Restart the connection in that app.
- *Edit refused after a change.* Ask for the current cut and a fresh preview. An older revision can no longer safely identify your edit.

### Disconnect

Disable or remove the ConceptStudio extension or local server in the AI app that you connected. End any running session there. Verify that a new conversation no longer offers Studio tools. Removing a connection leaves your saved film and any material already sent to the provider in place.

[Contents](#contents)

---

**VI  /  Reference**  ·  Chapter 24

## Resolve common issues

### Read a failure message

When something fails, Studio says what happened, what it cost when it knows, and what to do next. When one place fixes it, a button such as **Open Settings** or **Open Compute** takes you there. **Details** holds the original text, and **Copy details** copies it. When Studio doesn’t recognise a failure, it says so and offers **Report a problem…**. Remove private names from the copied text before you share it.

Studio says that nothing was sent or charged only when the message shows it. After a lost connection, assume that work already running at RunPod may still be billing. If RunPod has no free worker place for you, see [Worker places](#worker-places).

### The screen differs from the illustration

Check the checkpoint first. A single bus shot means you are in rehearsal. Four assets with no takes means direction. If *Arrival* has three framings, you can edit. If you see an old cut, reopen the intended folder through **File → Open project…**. Several copies can have the same production name.

If an export lists missing media, unpack the whole checkpoint again in a separate folder. Moving *production.json* alone leaves the movies behind. For connection problems, see [If it doesn’t connect](#if-it-doesnt-connect).

### Enable Render for a shot

Open the shot’s issues and check the model, words, timing and pictures. For LTX, [check the duration](#time-a-longer-ltx-shot). If you have a last picture, add a first picture and turn off **Draft**. For a draft, use text alone or a first picture. If you changed the camera after writing, review the new staging and the prompt separately.

### Recover a job after a lost connection

[Before you close Studio](#before-you-close-studio) covers takes, RefPack builds and rentals separately. Start there if you closed the app with work running.

Open **Compute** and select the job. Choose **Check job**. If the job has started, let it finish or request a stop. For an unconfirmed submission, match the time and identifier against the provider’s job list before trying again. A second submission can incur another charge.

If a result is waiting, use **Collect** when offered. Keep the original production folder accessible. When Studio collects a take separately after a scene error, preserve that copy while restoring the scene.

### Find an option that isn’t there

- **Speed**, frame controls and beat cues need **Advanced** at the top of the window.
- **Serverless quality** appears only for H3 shots.
- **Appearance** and **Name…** appear when a character, place or prop has two looks.
- **Through** and **Reroll last take with a new seed** appear in the render review only when [the shot allows it](#render-several-shots-or-reroll-one).
- **Cast** appears in **New scene** when another scene in the film has a cast.

### Restore a missing file

Use **Locate folder…** if a project moved. For missing RefPack sources, open the asset and choose **Restore source media**. Supply the originals. After changing pictures, inspect any approved sheet that uses them and renew the approval.

### Confirm a cloud machine has stopped

Check **Compute**, then the RunPod dashboard. Match the machine by its ID. A stop request can take time. Verify the stopped state. Retained storage is a separate decision. Check saved copies before removing a disk.

### Get help with a specific job

Note the screen, the action you took and the result. Include the model, the route, the approximate time and the job identifier. Crop unrelated projects and account details from any screenshot.

Choose **Help → Report a problem on GitHub…** to write it up where others can read and answer it. You need a GitHub account. If it involves private pictures or people, choose **Report a problem by email…** instead. Both start a draft with your app and macOS versions filled in. Nothing is sent until you send it.

[Contents](#contents)

---

**VI  /  Reference**  ·  Chapter 25

## Shortcuts and project files

### Keyboard reference

- `Command-N` opens New scene. `Command-O` opens a project folder. `Command-S` saves the project or the caption you are editing.
- `Command-Option-1` opens Production. `Command-Option-2` opens Cast & World. With a scene selected, `Command-Option-3` opens Scene Shots and `Command-Option-4` opens Scene Edit. `Command-Option-5` opens Screenplay when the film has one.
- In adapter training, `Command-[` goes back and `Command-]` goes forward. `Command-?` opens ConceptStudio Help.
- `Command-Option-/` opens this manual at the screen you’re on.
- `Command-F` and `Command-Shift-F` search the film. In **Screenplay**, `Command-F` finds words in the script instead.
- In **Screenplay**, select a passage and press the `Up` or `Down` arrow for the one before or after.
- In **Review**, click a picture and press an arrow key for the one before or after.
- In **Take review**, press `Space` for play or pause, the `Left` and `Right` arrows to step, `I` and `O` to mark the range, and `Command-Return` to choose the active take.
- In Blockout’s camera view, press `Escape` before releasing the mouse to cancel a drag.
- In **Edit**, `Space` plays or pauses, `J` plays backwards, `K` pauses and `L` plays forwards. Repeat `J` or `L` to increase speed up to 4×. If the clip cannot play in reverse, `J` steps back one frame. `Command-B` splits, `Command-Z` undoes and `Command-Shift-Z` redoes the edit.
- `Command-Shift-W` closes the project. Check unfinished work first.

### Move a project

Save, close the project and copy the whole folder. A film’s folder also holds its Undo history, with earlier versions of your words, so whoever gets the folder gets those too. Open the copy and play a chosen take before removing the old folder. Copy separately linked media and adapter files too. Account credentials stay on the original Mac. The film brings its own copy of everything it uses from its World. The World’s earlier versions stay on the original Mac. On the new Mac, open **Cast & World**. If the World is on Hugging Face, choose **Download** followed by its name. If it isn’t, choose **Keep** followed by its name to go on saving to it there.

[Contents](#contents)

---

**VI  /  Reference**  ·  Chapter 26

## Glossary

Choose **Definitions** on a shot or training screen for terms used there. For more detail, open **Help → ConceptStudio Help → Glossary**.

### Access token – Concept

**Access token**  A private code that gives Studio or a worker permission to use files on a service. A read-only token permits downloads.

**Adapter**  A small model you load alongside a base model to bring a particular face, outfit, style or action into a shot.

**Aim lock**  A camera setting that keeps the selected subject in the frame as it moves.

**Appearance**  One look of a character, location or artifact, with its own pictures, description and RefPack. *Long hair* and *short hair* can be two appearances of the same person.

**API key**  A private code that lets Studio use a service through your account. The service bills that account for paid work.

**Artifact**  A prop or outfit you keep in Cast & World, such as a lantern or a jacket. An outfit gets its wearer in the scene.

**Aspect ratio**  The shape of the frame, expressed as width to height. A 16:9 frame is wider than it is tall.

**Base model**  The model an adapter was trained to work with. Check the model name and version when you import an adapter.

**BF16**  A way of storing model numbers with 16 bits each. It uses more memory than INT8. Studio checks the selected model before sending your job.

**Blocking**  The positions and movements you plan for the cast and camera before filming.

**Blockout**  The rehearsal space where you place actors and props, set the camera and plan movement before rendering.

**Canvas**  The width and height of the picture in pixels. For export, it sets the frame that every shot must fit.

**Caption**  A description stored with a training picture or clip. It tells the model what changes between examples.

**Caption skill**  The instructions that tell the captioning model which details to describe and how to format the text.

**Checkpoint**  A saved stage of a project or training run. A City Lights checkpoint lets you start at a particular lesson. A training checkpoint holds the weights learned so far.

**Clip**  One continuous stretch of picture or sound. In H3, Clip is the standard recipe for rendering a take.

**Cloud GPU**  A graphics processor in a remote computer you rent by the hour, to train adapters or run your own captioning model. Takes render on Serverless.

**Cockpit**  The controls for running a shot on RunPod Serverless or your own ComfyUI server. Use them to inspect the workflow and choose how the shot is run.

**Concept**  What an adapter should learn from the examples, such as Nora’s appearance or the cut of her jacket.

### Crop – Hold

**Crop**  The area of a picture you keep. A tight crop can make a face easier to see while leaving the clothes out of view.

**Dataset**  The pictures, clips and captions you collect to teach a model a subject or action.

**Dataset revision**  One saved version of a dataset. Use the same revision to compare two training runs fairly.

**Denoising**  The gradual process of turning visual noise into an image or video under the direction of the prompt and references.

**Distilled model**  A model trained to reproduce another model’s results in fewer steps. Look for this label in the LTX shot settings.

**Draft**  A version you can revise. In LTX Setup, Draft makes a first pass you can review before enlarging a take you select.

**Export**  A copy of the finished work for viewing or for another editor. Keep the project folder to revise the original.

**Frame**  One picture in a movie. At 24 frames per second, moving the playhead by 12 frames changes the time by half a second.

**Frame grid**  The frame counts a particular model accepts on Studio’s 24 fps clock. MiniMax H3 uses 17k + 5 frames and LTX-2.5 uses 8k + 1 frames (up to 993). Studio fits a requested duration to the selected model’s grid.

**Frame interpolation**  Making new pictures between existing frames to smooth movement. In Edit, this is the basis of Smooth motion to 48 fps.

**Frame rate**  The number of pictures shown each second, abbreviated to fps. It sets the length of a single frame.

**Full scene**  A way to guide H3 with the rendered action from Blockout. It uses your staged view, including the set, camera and movement.

**Gait**  The movement or pose an actor uses at a mark, such as walking, running or sitting.

**GPU**  A chip that does much of the calculation behind a render. Your Mac can play and edit takes created on a cloud GPU.

**Guide frame**  A picture taken at a particular moment in a rehearsal to guide the composition of the rendered shot.

**H3**  The default video model in a new production. It can use separate references for a person, clothing and a place.

**Hold**  The time a person or camera stays at a mark before moving on.

### Hub – Metadata

**Hub**  Hugging Face’s online library of models and datasets. Studio can download assets from a repository or publish files to one.

**Identity**  The features that make a person recognisable when the camera angle, clothing or lighting changes.

**Image to video**  A way to create a shot from a starting picture. The first frame establishes the composition.

**Ingredients**  An LTX render that uses an approved reference sheet to bring several subjects and objects into one frame.

**Inpainting**  Changing the area inside a mask while using the surrounding picture as a guide.

**INT8**  A compact 8-bit format for model files. Match this choice to the copy installed on the pod.

**Keychain**  The macOS store for passwords, keys and other account details. Each collaborator connects their own accounts.

**Latent**  An encoded version of the picture or clip that the model can keep working on. Save it with an H3 take for later refinement.

**Look-through**  The view from the shot camera in Blockout. Check it to see what falls inside the final frame.

**LoRA**  A kind of adapter. Its strength controls how much the learned subject or behaviour influences the shot.

**LTX-2.5**  A video-and-audio model in Studio suited to text, first/last frame clips, Draft previews and Ingredients reference sheets.

**LUFS**  A measure of perceived loudness. Use it to compare the level of your finished film with another mix.

**Managed pod**  A rented GPU computer that Studio starts and monitors for you. Check its running jobs and stop it in Compute.

**Mark**  An instruction at a particular time that sets the position, pose or direction of an actor or camera.

**Mask**  A map of the part of the picture you want to keep or change. A moving mask follows the subject from frame to frame.

**MCP**  Model Context Protocol, the connection between Studio and a compatible AI app. The app can read, search, edit and export films. It can start paid work only within an amount you approved in Studio.

**Megapixel**  One million pixels. Studio uses the megapixel setting and aspect ratio together to choose a render size.

**Metadata**  Information kept with a file, such as the model, prompt and settings used to make it.

### Model weights – Seed

**Model weights**  The files that contain a model’s learned behaviour. A cloud worker needs access to these files before it can render.

**Negative prompt**  A description of something you want the model to avoid, such as a second person in an otherwise empty street.

**Overfitting**  When an adapter copies too much from its examples. Nora turning up in the same room despite a new location is one sign.

**Placement**  One use of a shot in the edit. Repeating a shot creates another placement with its own trim.

**Plate**  A picture or movie of a set used as a background. An empty rooftop makes a useful plate for a shot of Nora.

**Pod**  A rented computer with a GPU. Rental time includes preparation and idle time, even between jobs.

**Production**  The project folder for one film. It holds scenes, shots, takes and edits, plus the cast and locations the scenes share.

**Prompt**  The directions sent to a model. For video, include the action, framing and the sound you want to hear.

**Provider**  The service that runs a model or supplies computing time through your account.

**Ref2VA**  The H3 mode that uses reference images or clips to guide a video and its sound. Use it to keep a character or outfit recognisable across shots.

**Reference sheet**  One picture assembled from several views of characters, outfits and places. Approve it for a shot before using Ingredients.

**RefPack**  A prepared set of pictures or clips and a description that H3 can use as a reference for a person, outfit, object or location.

**Rendering**  Turning a shot plan into a playable take. Each new render creates a separate result.

**Resizing**  Changing a picture’s pixel dimensions by calculating pixels on a new grid, without reconstructing new detail.

**Resolution**  The actual dimensions of a picture in pixels. Two frames can have the same shape and different resolutions.

**Scene**  A group of shots with a shared edit. Its cast says who is in it, how they look and who wears what.

**SDR**  Standard dynamic range. This is the picture format used for the local New set operation.

**Seed**  A number that sets the starting noise. Keep it fixed when comparing two versions of a shot on the same model.

### Serverless – Worker

**Serverless**  A way to submit a job without managing a rental. The provider starts workers as needed and handles shutdown.

**Shot**  One planned view of the action. A shot can have several takes, each with a different result.

**Subject mapping**  Identifying which people or objects appear in each training example. In a group photo, check every assignment.

**Take**  One version of a shot. Choose a take to use it in the edit, or keep several for comparison.

**Temporal consistency**  How well details hold together from frame to frame. Watch Nora’s hairline and jacket seams as she turns.

**TensorBoard**  The charts in Monitor that show how training is progressing. Use the charts alongside sample pictures.

**Text to video**  A shot directed by words alone. Set both frame sources to None in Staging to start without guide pictures.

**Token**  In a model, a small unit of input, such as part of a word or a patch of a picture. For account permissions, see Access token.

**Training**  Teaching a model from examples. In Studio, the result is usually an adapter that you can reuse in other shots.

**Trigger word**  The name or phrase associated with a trained subject. Use it in a prompt when calling up that subject.

**Trim**  A change to where a placement starts or ends. The original take stays intact.

**Upscaling**  A model reconstructs detail at a larger size. A 2× pass doubles the width and height. Resizing changes the pixel dimensions. Interpolation adds frames.

**Validation**  Checking results against examples kept out of training to see how well the model handles new material.

**Verdict**  Your decision about a take, with the reason. Earlier verdicts stay in the take’s history.

**VRAM**  The memory on a graphics card. The model, frame size and length of the shot all affect how much is needed.

**Whole-person identity**  A training goal that keeps the face and build recognisable while allowing changes to clothing, pose and setting.

**Worker**  The computer that picks up a job and runs it. For a serverless take, the worker loads the model and prepares the movie.

**World**  The characters, locations and artifacts a film draws from. Every film has one, and several films can use the same one. Each film uses one exact version of it.

[Contents](#contents)

---

**VI  /  Reference**  ·  Chapter 27

## Optional appendix for Terminal users

### Inspect a saved cut

Use Terminal to inspect a saved edit or export it from a script. For a visual review, use **Edit** instead. Choose **File → Open project…** in Studio and select the folder once to grant access. If the project stays open, Studio reloads the cut after a change. Use a disposable copy of [03 · Edit](City%20Lights.zip) and its absolute path. When using the signed app from Terminal, create the export folder inside that copy. Run `"$APP" production --help` after the first example for the commands available in your version.

```
APP="/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio"
P="$HOME/Movies/City Lights"
"$APP" production inspect "$P"
```

### Export a scene

In *City Lights*, find *Rooftop scene* in the inspection and copy its identifier. Put it in place of **SCENE_ID**. The following command creates an Exports folder inside the project and saves an H.264 movie there.

```
mkdir -p "$P/Exports"
"$APP" production export "$P" --scene "SCENE_ID" \
  --out "$P/Exports" --codec h264
```

Keep `--scene` to export only the roof. In [03 · Edit](City%20Lights.zip) and [04 · Screening](04%20Screening.zip), omit `--scene` and its identifier to include the bus. If a scene has no placements, **Play film** lists it as omitted. The whole-film command stops and names it so an unattended export cannot silently lose a scene.

Inspection lists the saved shots, takes and placements. Frame counting begins at zero and the out frame is excluded. The export uses the saved cut without starting a render job. Add `--subtitles` to save the spoken lines as an .srt file beside the movie.

### Check render costs

In the same Terminal window, use the project folder you set above.

```
"$APP" production spend "$P"
```

The report reads saved job receipts without starting a render. Each entry in `lines` represents one attempt, repair or finish. Use `estimatedCost` for that job and `knownEstimate` for the sum of recorded estimates in US dollars. A job still waiting in **Compute** appears once it has a receipt.

In the supplied *City Lights* project, the known total is $0.18. Some takes have no recorded price, so the report leaves out `perChosenTake`. With a complete set of prices and at least one chosen take, this figure divides the cost of all attempts by the number of chosen takes.

For a dedicated rental, look in `production inspect` for the approved hourly rate (`approvedHourlyRate`), job limit (`appliedJobCap`) and maximum authorised spend (`authorizedCeiling`) saved with the attempt.

### Choose a take or trim from Terminal

Two more commands change the saved cut without opening Studio. In `scenes`, find *Rooftop scene*. Copy its `id` and `revision`. Under `shots`, find *Arrival*, copy its `id` and the `id` of another delivered take in `takes`. For the trim, use the `id` of the placement whose `shotID` matches *Arrival*. Neither command starts a render job.

```
"$APP" production choose "$P" --scene "SCENE_ID" \
  --shot "SHOT_ID" --take "TAKE_ID" --revision "REVISION"
"$APP" production inspect "$P"
```

To preview either change first, add `--dry-run`. Check that `saved` is false and review `movedTrims`. Save by running the command without that flag. After saving a choice, use the revision from the new inspection for the trim. This example keeps frames 12 through 47 of one placement.

```
"$APP" production trim "$P" --scene "SCENE_ID" \
  --placement "PLACEMENT_ID" --in-frame 12 \
  --out-frame-exclusive 48 --revision "REVISION"
```

Choosing a take changes every placement of that shot. If existing trims would move, the command lists them and stops. Add `--accept-moved-trims` to continue. With a revision, a command stops if the cut has changed since the inspection.

### Find a line in the screenplay

Use the same practice folder. If the script is missing, [add the supplied screenplay](#follow-the-script-through-the-cut). Look up every occurrence of a sound cue, then ask which passages you linked to a particular shot.

```
"$APP" production script "$P" --find "CLICK"
"$APP" production script "$P" --scene "SCENE_ID" --shot "SHOT_ID"
```

These commands read the saved script and links. After a rewrite, look for `linksToReview` and resolve those passages in Studio.

### Check a captioning job

For captioning commands, run `"$APP" caption --help` in the same window. Use **validate** to check a job file and **show-prompt** to inspect one sample before running a batch. Give the installed app an absolute path it can read. Opening a film does not grant access to unrelated job files.

From a source checkout, run these commands at the repository root to inspect both prompts without contacting a model.

```
swift build --package-path app --product ConceptStudio
DEV="$(swift build --package-path app --show-bin-path)/ConceptStudio"
"$DEV" caption validate app/Examples/job.example.yaml
"$DEV" caption show-prompt app/Examples/job.example.yaml solo.png
"$DEV" caption show-prompt app/Examples/job.example.yaml solo.png --critic
```

To preview a batch, add `--dry-run` to `caption run`. This can list a remote dataset but stops before inference. Check the selection and destination. Using `--no-push` alone can still incur captioning costs.

[Contents](#contents)
