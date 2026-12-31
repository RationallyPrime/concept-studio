# Product

<!-- impeccable:product-schema 1 -->

## Platform

ios

Recorded as `ios` because Impeccable's list names the design language the app renders (Apple's),
and has no macOS value. The app is a native **macOS** app in Swift and SwiftUI (macOS 15 or later,
Apple silicon): apply Apple's semantic colour, labelling and native-control principles, but Mac
window, sidebar, pointer, keyboard and menu conventions, never phone navigation or touch sizing.
There is no Windows or Linux version. The `production` and `caption` commands are this Mac app,
run from Terminal. They are documented in the [Terminal appendix](../app/docs/manual/Manual.md#optional-appendix-for-terminal-users) and each command’s `--help`.

## Users

- **A filmmaker with a MacBook and a scene in mind.** They may have no machine-learning background.
  They want to try two ways of playing a moment, keep one, and leave with a cut. The free practice
  project has to be enough to learn the edit. A paid render is a later, priced choice on their own
  accounts.
- **A person who wants a model to learn one thing.** They bring a folder of photos or clips of a
  person, a pet, an object, a style or a movement. Their job is a trained LoRA without a terminal,
  a graphics card or a computer left running, and they need to see the price before they pay.
- **The owner and other repeat users.** They know the models and want the shot controls, the
  training recipe and their last choices without another introduction. The app has to stay faster
  than doing the same work by hand.

## Product Purpose

ConceptStudio is where one person on a Mac directs a short generative film. They set the frame,
rehearse the action, describe the shot, render a few performances, choose a take and cut the
scene. When the base model does not already know a face, a garment, a place, a style or a
movement, the same app prepares the examples, writes the captions and trains a small adapter
they can use in a later shot.

The practice film *City Lights* is the first success: three framings of Nora on a rooftop, compared
and cut on the Mac, with no account and no charge. The next success is a take they paid for on
purpose, after reading the price, that comes back and plays in the cut. The training success is
the same kind of finish: one concept learned, the adapter back on the Mac, and the rented
computer stopped.

## Positioning

- **Direct the moment, then keep it.** A production holds scenes. A scene holds shots. A shot can
  have many takes. Each use of a shot in the edit is its own placement, so the same shot can be
  trimmed or cropped differently in two places, with its own finish. Approving a performance records a verdict. Choosing a take updates every placement of that shot. Studio maps trims by time and asks before moving them. The
  manual's [opening map](docs/manual/Manual.md#from-production-to-edit) and
  [choose-a-take chapter](docs/manual/Manual.md#choose-the-framing-that-tells-the-story) are the
  precise version.
- **Follow the story.** Start a scene from a screenplay heading or a shot from a passage.
  Follow a line to its performance and see what the cut still needs. When a rewrite makes
  a link ambiguous, the director decides where it belongs.
- **Cast and places outlive the scene.** Each film uses one version of a World. Characters,
  locations and artifacts can have several appearances, each with its own pictures and RefPack.
  Give Amara a travelling cloak for a scene and remove it for a single shot. Share her chosen
  voice with the World. Keep her auditions and approved readings in the film. Approval alone
  leaves the soundtrack alone. Add the reading in Take review or use it to animate one speaker.
- **Show the model only what the shot needs.** An H3 RefPack prepares references once.
  Make as many useful sets as you need. Keep Amara and her cloak separate for changes of
  costume. For a recurring look, a single picture of her wearing it can use fewer tokens.
  Every selected reference still counts towards the shot’s limits. Check the worker and
  estimate offered for that shot. A smaller pack alone cannot guarantee a cheaper card.
  Train an adapter when a concept needs to hold across many different poses and settings.
- **Rehearse before spending.** Blockout places actors and props and moves the camera.
  Direct a shot with words, guide frames or the rehearsal itself. H3 is the default.
  Advanced lets you choose LTX-2.5. Long H3 takes need a prompt model to write each
  window. For a short source-clip edit you can supply all six sections yourself.
- **Make spending visible.** Show estimates before submitting a Serverless job. Distinguish
  calls to a connected AI provider from worker charges. A training rental bills by the hour
  and can run beside rendering. Show its idle timer, spending guard and any unsaved results.
  Estimates and automatic stops have limits. Explain how to check the final bill and recover work.

## Operating Context

A director may return to the film days later. Local editing must work offline.
Account checks, provider requests and paid jobs have distinct consequences.
When a connection fails, show what was saved and what can still be collected.

## Capabilities and Constraints

Keep the shot and its alternatives editable. Show the cost before a paid action and the
saving destination before an upload. Keep expert model and training settings available
without requiring a beginner to choose them. Follow [owner decisions](../docs/ADR-LOG.md)
for training steps, disclosure and publication.

## Brand Commitments

- The working name is ConceptStudio. The interface does not depend on the wordmark.
- The app icon is the brass loupe on a cream print, recorded in [DESIGN.md](DESIGN.md). The artwork
  is `Packaging/ConceptStudio.icon/Assets/artwork.svg`.
- The design language is the app's own. The owner's portfolio (hakonfreyr.com, an engineering
  drawing set) is the quality bar for coherence. It is not a style to copy.
- **Voice.**
  - Plain, exact operating copy.
  - Every screen explains itself in a sentence and names the consequence of each action,
    including what it costs.
  - Real terms are defined where they are used.
  - No marketing copy, slogans or calls to action inside the app.
  - Sentence case.

## Evidence on Hand

Use the City Lights practice edit, [verified releases](docs/APP-STATUS.md) and
[worker screenings](docs/SERVERLESS-RENDER.md#screening-the-render-queues) to evaluate claims.
A first-time filmmaker should be able to choose a performance, explain its effect on the
edit and export the scene without a paid job.

## Product Principles

1. **Money before spending.** The user sees the cost of a step, and how it stops, before committing
   to it.
2. **The choice is the product.** In a film, that choice is which take plays and where it is
   trimmed. In training, it is what the trigger holds and what the caption leaves free. The
   interface shows the choice and the consequence.
3. **One obvious next action.** Every screen has one primary action in view and explains itself in
   a sentence. Depth is available, never in the way.
4. **The user's pictures lead.** Footage, prints and captions carry the interest. The interface
   frames them.
5. **Beginner first, expert fast.** Guidance and defaults on the first run. Remembered choices,
   shortcuts and direct controls on every run after.

## Accessibility & Inclusion

- WCAG 2.2 AA contrast for text, plus 3:1 for controls and boundaries in both appearances.
- Full keyboard operation and VoiceOver labels on every control.
- Status is never carried by colour alone.
- Users include non-native English speakers.
