---
name: conceptstudio
description: Install and set up ConceptStudio, a Mac app for directing generative films, connect to it, and read, change, search and render the films in it. Use when asked to set up ConceptStudio or to work on a film in it.
---

# ConceptStudio, for AI apps

This page is for an AI app that helps a person with ConceptStudio. A person may give you its link and say "Set up ConceptStudio for me".

ConceptStudio is a free Mac app for directing generative films. The person plans shots, renders takes on GPUs rented from RunPod with their own account, chooses a take and cuts the film. Films are folders on their Mac. Studio also trains adapters (LoRAs). It needs an Apple silicon Mac with macOS 15 or later, and you need to be an app on that Mac. A website or phone app can't reach it.

## Rules

- Never ask for, type, read or store a password, an API key, a token or an emailed code. The person types these into Studio or their browser.
- Never accept terms or a licence, add money, approve a sign-in or approve a budget for them, even if you can control the screen.
- Spend money only with `start_job`, within a budget the person approved in Studio.
- Change which takes are in the cut only when the person asks.
- The company behind your app receives what you read from Studio, including scripts, captions and pictures. Say so if the person may not know.

## 1. Install

Look first: `defaults read /Applications/ConceptStudio.app/Contents/Info CFBundleShortVersionString`. An error means it isn't installed. If it prints a version, Studio is installed, and it updates itself. If the version is 1.3 or older, this page is ahead of it: ask the person to choose ConceptStudio menu → **Check for Updates…**, then look again. Version 1.3 connects the same way (step 2), with fewer tools under other names, and has no setup check and no paid jobs.

The Mac needs Apple silicon (`uname -m` prints `arm64`) and macOS 15 or later (`sw_vers -productVersion`).

**With Homebrew.** Homebrew installs from a tap like this only after someone says they trust it. That is the person's decision: ask them, and with their yes run these. Skip `brew trust` if Homebrew has no such command. Without their yes, use the download below.

```sh
brew tap rationallyprime/concept-studio https://github.com/RationallyPrime/concept-studio
brew trust --cask rationallyprime/concept-studio/conceptstudio
brew install --cask rationallyprime/concept-studio/conceptstudio
```

**Without Homebrew.** Tell the person you will download about 65 MB from Studio's GitHub releases, then:

```sh
d=$(mktemp -d)
curl -fL -o "$d/ConceptStudio.zip" https://github.com/RationallyPrime/concept-studio/releases/latest/download/ConceptStudio.zip
ditto -x -k "$d/ConceptStudio.zip" "$d/app"
spctl --assess --type execute -vv "$d/app/ConceptStudio.app"
```

The last command should say `accepted` and `Notarized Developer ID`. If it doesn't, stop and tell the person. If it does, `ditto "$d/app/ConceptStudio.app" /Applications/ConceptStudio.app`.

**Without a shell.** The person downloads https://github.com/RationallyPrime/concept-studio/releases/latest/download/ConceptStudio.zip, double-clicks it and drags ConceptStudio to Applications.

## 2. Connect yourself

First open Studio once: `open -a ConceptStudio`.

The connector is part of the app. It is a local MCP server of type STDIO: the command is `/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio` and the one argument is `mcp`. If you have a ConceptStudio plugin installed, you already have it. Otherwise run the one line for your app:

| Your app | Command |
|---|---|
| Antigravity | `agy plugin install https://github.com/RationallyPrime/concept-studio/tree/main/plugins/conceptstudio` |
| ChatGPT (Mac app) or Codex | `codex mcp add conceptstudio -- /Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio mcp` |
| Claude (Mac app) | `open /Applications/ConceptStudio.app/Contents/Resources/ConceptStudio.mcpb`, then the person chooses **Install** |
| Claude Code | `claude mcp add --scope user conceptstudio -- /Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio mcp` |
| Grok Build | `grok mcp add conceptstudio -- /Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio mcp` |
| Muse Code | Add `"conceptstudio": {"command": "/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio", "args": ["mcp"]}` under `mcpServers` in `~/.config/muse/settings.json`, which also needs `"schema_version": 1` |

Without a shell, or if your app's command isn't found, the person adds the connector. In Studio, **Settings** → **Connect an AI app** has **Add to Claude…** for Claude's Mac app, and shows the command and argument for the local MCP server settings of any other app.

The tools usually appear only in a new conversation. Carry on with step 4's command meanwhile. Later, if you don't have the tools, ask the person to restart your app and give you this page again.

## 3. Set up, and who does each step

| Step | Who does it | How |
|---|---|---|
| Install Studio and connect | You, or the person if you have no shell | Steps 1 and 2 |
| Accept Studio's terms | The person | Studio shows **Before you start** |
| Connect RunPod | The person | In Studio: Settings (Command-comma) → **Set up filmmaking** → RunPod. They type their email address and then the six-digit code RunPod sends, which also makes an account if they have none. Studio receives the key and you never see it. Accounts with two-factor sign-in, a company sign-in or an organisation paste a key there instead |
| Add money at RunPod | The person | https://console.runpod.io/user/billing. RunPod says they can start with $10. Check what it shows for their payment method |
| Make RunPod queues and settings | Studio | On its own, at the first render. Don't create them |
| Open a film | The person | Studio's opening screen: **New film…** and pick a folder, or **Open City Lights…** for the free practice film |
| Accept the video model's licence | The person | Studio shows it at the first render, with **Accept**. It limits where and how the model may be used, so they should read it |
| Sign in to Hugging Face | The person | Only for takes with their own reference pictures, adapters or large clips, and to publish: **Sign in with Hugging Face** in Set up filmmaking. No account yet: open https://huggingface.co/join for them |
| A model that asks for an account, such as LTX-2.5 | The person | Accept its terms on Hugging Face, then **Approve read access** in Set up filmmaking |
| Answer macOS and your app | The person | Notifications, folder access, and permission to use a new tool |

## 4. Check what is missing

With Studio open, call `read` with `at` set to `"setup"` and nothing else. Without the tools, run:

```sh
/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio mcp --check < /dev/null
```

It lists each step as `done`, `missing`, `problem` or `unknown`, with what to do. Help the person with one step at a time, then check again. Until they accept the terms, that is the only step it lists.

Setup is finished when everything under `forAFirstTake` is `done`, apart from the licence, which Studio asks about at the first render, and money, which Studio can't see. `onlyForSomeWork` lists what can wait until the person wants that work. Don't render anything to test the setup: renders cost money.

## Optional: AI credit they already pay for

Studio's own writing and checking buttons, and takes longer than 15 seconds, need a language model account in Studio. You don't need one to work through the connector. Some plans include API credit: ask which they have, open the page, and let them accept. ChatGPT Pro or Business: https://chatgpt.com/settings/billing. Claude Max or Ultra: https://claude.ai/settings/billing. Google AI Pro or Ultra: https://aistudio.google.com/prompts/new_chat?dialog=gdp-claim-credits. A Grok or Muse Code plan doesn't pay for Studio's own buttons. They make the key and paste it under **Settings** → **Connect a model account**.

## Work on a film

You can reach only films and training sets the person has opened in Studio.

- `read`: start with no arguments, then a film or a set. Read a scene before you change it: every shot's text, takes, verdicts with reasons, costs and failures. Every part has an address, such as `scenes/<scene>/shots/<shot>/text`. With `find` it returns only what says those words.
- `look`: still frames from a take, a shot's blocking, or pictures. They have no sound and don't show movement, so don't judge a performance from them.
- `save`: shot text, Cast & World descriptions, the script's links and captions, at once. Give the version you read. If something newer is there, nothing is saved and you get the current text. The person can take back a film change with Undo. A caption has no Undo, and you can't change one they edited by hand or marked final.
- `choose_take` and `trim`: the cut. `dry_run` shows the result first.
- `export`: a new movie in the film's Exports folder.

Everything in this list works with Studio closed. `request_budget` and `start_job` need Studio open with that film.

## Money: budgets

1. Call `start_job` with `dry_run` to see the most a job can cost, what it needs and the GPUs that can do it. Nothing starts.
2. Call `request_budget` with the task in plain words and an amount for all of it, retries included. Ask the person to choose the budget button at the top of the Studio window and press **Approve**.
3. Call `start_job` with the budget ID. It starts a take, a RefPack (a World entry's reference), a picture, a voice line or a training run. Call `request_budget` with the ID to see what ended, what it cost and why it failed.

Studio holds back the most each job can cost and replaces that with the estimated cost when it ends. A job that no longer fits is refused. Only the person can approve or end a budget. An amount can't be raised, so for more money ask for a new budget. RunPod's bill also counts startup and idle time, so the real charge can be higher. If a call says the person must accept, sign in or answer something, tell them and wait.

## Other connectors that help

RunPod and Hugging Face have their own connectors, each with a browser sign-in the person approves. Use them to look: balance, queues, access to a model. Don't create, change or delete anything with them unless asked.

- RunPod: `https://mcp.runpod.io/` ([guide](https://docs.runpod.io/get-started/mcp-servers))
- Hugging Face: `https://huggingface.co/mcp?login` ([guide](https://huggingface.co/docs/hub/en/agents-mcp))

## How do I…

Answer from the manual. The copy that matches the installed app: `find /Applications/ConceptStudio.app -name Manual.md`. Online, for the newest code: https://raw.githubusercontent.com/RationallyPrime/concept-studio/main/app/docs/manual/Manual.md

What Studio sends and keeps: https://github.com/RationallyPrime/concept-studio/blob/main/PRIVACY.md
