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
- A network volume you rent separately stays after its pod is removed, and keeps costing until
  you delete the volume in RunPod.
- On RunPod's Community Cloud the automatic stop only works while ConceptStudio is open and
  online. On Secure Cloud, running one of ConceptStudio's own images, the rented computer can
  also stop itself.
- Prices the app shows are RunPod's listed prices at the time it asked. Your RunPod bill is the
  bill.
- RunPod's own console is the record of what is running. Check it when in doubt, and before
  you walk away from a long job.

## 3. Model licences are yours to follow

ConceptStudio does not contain the image and video models you train and render with. It
downloads the ones you choose from Hugging Face onto the computer you rent. Each model has its
own licence, written by its publisher and linked in the app where you choose the model. You
accept that licence yourself, and you are responsible for following it.

The points below are reminders of conditions that are easy to miss. They are not the licences
and do not replace reading them.

- **MiniMax H3** (video) is published under the MiniMax H3 Community License Agreement. It does
  not permit using the model, adapters made from it, or what they produce in the European
  Union, the United Kingdom, the Republic of Korea or the United States of America. The
  licence does not say whether that is judged by where you are or by where the rented computer
  is, so count both: do not use the model if you are in one of those places, and do not rent a
  computer there to run it. A business whose products earn more than 20 million US dollars a
  year needs MiniMax's written permission.
- **MiniMax H3 Image** has its own agreement, the MiniMax-H3-Image Community License Agreement.
  It excludes the same places in the same way. You need MiniMax's written permission if you
  and your affiliates earn more than 1 million US dollars a year, or if you offer the model to
  others as a hosted service.
- **LTX-2.3** is published under Lightricks' LTX-2 Community License Agreement and **LTX-2.5**
  under its LTX-2.x Community License Agreement. Among their conditions:
  - A business that earns 10 million US dollars or more a year, counted together with its
    affiliates, needs a paid licence. The LTX-2.5 licence leaves such a business only testing,
    evaluation and non-commercial research without one.
  - Whatever you earn, you need a separate commercial licence from Lightricks to use LTX in a
    product or service that directly competes with Lightricks' own, or is made to replace it.
  - Do not remove watermarks or provenance marks from what LTX-2.5 produces.
- Several other models allow non-commercial use only, or set conditions on commercial use.
- An adapter trained on a model is covered by that model's licence, including when you share
  it.
- Publishers generally claim no ownership of what you render, but their licences still set
  conditions on how it is used. Several forbid using the model to impersonate a person without
  that person's consent.

We do not check where you are, where the computer you rent is, or what you use a model for.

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
computer you rent for that job. For rentals on RunPod's Secure Cloud, your Hugging Face token,
and your Logfire token if you saved one, are also stored as secrets in your RunPod account, so
that the rented computer can read them. Those copies stay in your RunPod account after the pod
is removed, until you delete them there. We never receive any of them.

## 6. Your data

What leaves your Mac, and what we receive, is described in [PRIVACY.md](PRIVACY.md).

## 7. Contact

Questions and problems: <https://github.com/RationallyPrime/concept-studio/issues>.

To report someone using ConceptStudio against a model's licence or use policy, or for anything
you would rather not post in public, write to <privacy@sokrates.is>.
