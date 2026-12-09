# ConceptStudio terms of use

*Draft of 2026-12-09, not yet approved by the owner. Version 1.*

ConceptStudio is a Mac app for preparing pictures and clips, training adapters on them and
rendering shots with them. It is made by Hákon Freyr Gunnarsson and is free. By pressing
Continue on the "Before you start" sheet you agree to these terms. If you do not agree, press
Quit. If the terms change, the app shows the sheet again.

## 1. The software comes as it is

ConceptStudio is open source under the [MIT License](LICENSE). That licence applies in full:
the software is provided "as is", without warranty of any kind, and its author is not liable
for any claim, damages or other liability arising from its use.

This is a beta. Things will break. Keep your own copies of anything you cannot afford to lose.

## 2. GPUs are rented with your account and your money

Training and rendering run on computers you rent from RunPod, through your own RunPod account.
RunPod bills you directly. ConceptStudio is not part of RunPod and receives none of that money.

The app has a budget cap, an idle stop and a warning when you quit while a GPU is running.
**These are conveniences, not guarantees.** We do not run RunPod, your network or your Mac, and
we cannot know whether the limits you set match what you meant. Any of them can fail, and you
are responsible for what your RunPod account is charged either way.

Know these limits before you rent:

- A stopped pod still costs a storage fee until you remove it.
- On RunPod's Community Cloud the automatic stop only works while ConceptStudio is open and
  online. On Secure Cloud, running one of ConceptStudio's own images, the rented computer can
  also stop itself.
- Prices the app shows are RunPod's listed prices at the time it asked. Your RunPod bill is the
  bill.
- RunPod's own console is the record of what is running. Check it when in doubt, and before
  you walk away from a long job.

## 3. Model licences are yours to follow

ConceptStudio does not contain the image and video models you train and render with. It
downloads the ones you choose from their publishers onto the computer you rent. Each model has
its own licence, written by its publisher and linked in the app where you choose the model.
You accept that licence yourself, and you are responsible for following it.

In particular:

- **MiniMax H3 and MiniMax H3 Image** are published under the MiniMax H3 Community License
  Agreement. That licence does not permit use in the European Union, the United Kingdom, the
  Republic of Korea or the United States of America. If you are in one of those places, do not
  use these models.
- **LTX-2.3 and LTX-2.5** are published under Lightricks' LTX-2 community licences. Use is
  free for people and businesses earning under 10 million US dollars a year; a larger business
  needs a paid licence from Lightricks. Do not remove watermarks or provenance marks from what
  LTX-2.5 produces.
- Several other models allow non-commercial use only, or set conditions on commercial use.
- An adapter trained on a model is covered by that model's licence, including when you share
  it. Some licences also set rules for what you render.
- Several licences forbid using the model to impersonate a person without that person's
  consent.

We do not check where you are or what you use a model for.

## 4. What you make is yours, and your responsibility

Your pictures, clips, captions, adapters and renders are yours. We claim no rights in them.

You are responsible for having the right to use the material you train on, including the
consent of any person whose likeness you train an adapter on, and for what you make and
publish with the app.

## 5. Other services you connect

Captioning uses the model provider you choose (for example Google, Anthropic, OpenAI or
OpenRouter), and adapters can be stored in your Hugging Face account. Each of these is your
account, under that service's terms and prices. Your keys and sign-ins are stored in your Mac's
Keychain. They are sent to the service they belong to and, where a job needs one, to the
computer you rent for that job. We never receive them.

## 6. Your data

What leaves your Mac, and what we receive, is described in [PRIVACY.md](PRIVACY.md).

## 7. Contact

Questions and problems: <https://github.com/RationallyPrime/concept-studio/issues>.
