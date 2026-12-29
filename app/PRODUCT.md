# Product

<!-- impeccable:product-schema 1 -->

## Platform

ios

Recorded as `ios` because Impeccable's list names the design language the app renders (Apple's),
and has no macOS value. The app is a native **macOS** app in Swift and SwiftUI (macOS 15 or later,
Apple silicon): apply Apple's semantic colour, labelling and native-control principles, but Mac
window, sidebar, pointer, keyboard and menu conventions, never phone navigation or touch sizing.
There is no Windows or Linux version. The `production` and `caption` commands are this Mac app,
run from Terminal. They are documented in the manual's terminal appendix and in the [CLI guide](../docs/CLI.md).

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

- One person, often across several evenings: rehearse one night, render the next, train when a
  concept is worth the rental. A serverless take is a job. A training run is tens of minutes to
  hours on a computer billed by the hour.
- A film is a folder: scenes, takes, the edit, cast and voice recordings. A training project is a
  folder: media, captions, a job file and run records. Linked originals and adapter files have to
  move with the folder. Credentials stay in Keychain on that Mac.
- Hugging Face holds private RefPacks (`conceptstudio-refpacks`), private prepared shots
  (`conceptstudio-h3-cache`) and a World the user chooses to publish. Those three are not
  interchangeable. Deleting the preparation cache does not delete the cast.
- A paid job can be collected after a quit when Studio saved its id, on the same account, inside
  the provider's retention window. A RefPack build that was quit cannot be collected later. A
  submission that never received an id has to be found on the provider before anyone retries it.
- Welcome offers a new scene, a recent film or training project, and an offline demo with practice
  photos and simulated training. The City Lights project is downloaded from Help.

## Capabilities and Constraints

- **Film.** New scene asks for a project, a shape and a style. Later scenes can copy a cast.
  Setup writes the action. Blockout rehearses it. **Render…** reviews the cost, then submits.
  Takes can be compared, including blind, approved or rejected with a reason, repaired, or restyled
  into a new shot. Edit trims, splits and exports a scene or the whole film. Play film skips a
  scene whose cut is empty. A whole-film export from Terminal stops and names any scene left out.
- **Cast.** People, outfits, props and places are separate. Scene cast sets who wears what for the
  scene. One shot can override appearance and clothing. A RefPack is rebuilt when its pictures
  change. Older takes keep the pack they were made with and say so.
- **Training.** Import from a folder, Hugging Face or Apple Photos. One concept is the default:
  category, description, trigger and class noun. Identity, object and character concepts need a
  locator. Style and motion apply to the whole image. Captioning arrives per image. An optional
  second model can send a caption back once. The only mechanical check is that every mapped
  trigger appears exactly. Captions marked final are kept. The nine training screens stay in order:
  Images, Concepts, Mapping, Captioning, Review, Publish, Cloud GPU, Training, Monitor. Mapping
  appears only when a concept needs a locator.
- **Accounts and machines.** RunPod starts the workers and the training rental. Hugging Face
  supplies models, datasets and gated licences. Captioning uses a ChatGPT plan, OpenRouter, a
  provider key or the user's own vLLM server. The app is sandboxed and keeps secrets in Keychain.
  Its own code starts no subprocesses.
- **Disclosure.** Advanced is off for a first scene. It reveals the render model, speed and the
  deeper training controls. Hiding it keeps the saved settings. Confirmations are window alerts
  whose default is the safe choice. Quitting with a rented computer offers to keep it running and
  shows the price. Stop remains the default.
- **Owner decisions.** Accepted decisions in `docs/ADR-LOG.md` stay in force until the owner
  supersedes them. The nine training-screen names, the concept boundary, private dataset
  publication and the spending rules are among them. Propose changes to these decisions for owner review.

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

- **City Lights and the manual.** The practice project and the illustrated manual ship in Help.
  The rooftop edit can be compared and cut with no account. Figures are captured from the app's
  own views.
- **Offline training demo.** Synthetic practice photos
  (`app/Sources/ConceptStudio/Resources/Demo/images/`) with the trigger NORA7, and simulated GPU
  services.
- **Offscreen renders.** Renders of training screens, light and dark, at both window sizes, come
  from `scripts/render-app-preview.sh`. The sidebar column does not render faithfully offscreen.
- **First training run through a signed, notarised build (14 October 2026).** The app published
  the dataset, rented one RTX PRO 6000, drew 40 regularisation images and trained Qwen-Image-2.1
  for 10,004 steps in 1 h 19 min, for US$3.99 of GPU against a US$10 run budget. The adapter was
  pushed to Hugging Face and the idle computer stopped by itself.
- **Likeness adapter on the project's GPU images (15 October 2026).** On Qwen-Image-2.1, face match
  to held-out photos went from 0.05 to 0.34 after 2,500 steps.
- **Help and release evidence.** Check the [manual](docs/manual/Manual.md) against the app’s
  glossary and read [app status](docs/APP-STATUS.md) for installation and upgrade evidence.
  Use measured results for public claims. Keep hypothetical examples distinct from testimonials.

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
