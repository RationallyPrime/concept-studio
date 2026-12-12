# Image generation and editing everywhere: plan

Status: plan only, 2026-12-11. Nothing is built. Decisions marked **Owner** are Hákon's.

## Goal (owner, 2026-12-11)

The app can make a picture or edit one wherever it touches pictures: the adapter training set,
RefPack building in Cast & World, scene authoring (shot first and last frames, plates), and
Shots blockouts. It is not a separate tool: it is one action that shows up in every place a
picture can be added or opened.

- Models: OpenAI GPT Image 2.6 (Sunburst and Flare) and Google Nano Banana 3.
- Keys: the user's own OpenAI API key and Gemini API key. Sign in with ChatGPT does not offer
  image generation, so it is not a route. Pro subscriptions from both companies now include monthly
  API credit, so most users already have both keys.
- The calls go from the Mac. No pod is needed.

## What exists

- Both keys already have a home: the Keychain (`is.conceptstudio.keys`), as providers `openai`
  and `google` in `ConceptCore/ModelClient/Resolve.swift`, with Settings rows and key checks
  (`StudioSettingsView.swift`, `ProviderCredentialValidator.swift`). Nothing new to store.
- Nothing on the Mac calls an image model today. `GeminiClient.swift` is text only, and
  `ProviderModelCatalog` keeps `gpt-image` out of the picker for image-reading models.
- The render pod has a GPT Image node (`MMH3GPTImage`, node 111 in the cockpit graph, "Make
  Plate"), which reads `OPENAI_API_KEY` from a Runpod secret. It stays for cockpit runs; the
  Mac path does not depend on it.
- `MediaEditor` (crop, orient, PNG, frame grabs) and `InteractivePhotoCrop` are the only image
  pieces shared across areas. Every area imports pictures through its own picker.

## The two providers (read from their docs, 2026-12-11)

| | GPT Image 2.6 Sunburst / Flare | Nano Banana 3 |
|---|---|---|
| Model ID | `gpt-image-2.6-sunburst`, `gpt-image-2.6-flare` | `gemini-nano-banana-3` |
| Endpoint | Images API: `POST /v1/images/generations`, `/v1/images/edits` | Interactions API: `POST /v1beta/interactions` (`Api-Revision` header) |
| Input pictures | several, base first; mask, or markup (Flare and 2.6), not both | up to 14 reference pictures |
| Size | `WIDTHxHEIGHT`, multiples of 16, ≤ 3840 a side, ≤ 3:1, 0.66–8.3 MP, or `auto` | aspect ratio plus `2K` / `4K` / `8K` |
| Quality | `low` … `xhigh`, `max`, `auto` | thinking level |
| Live preview | up to 3 streamed partial images | none stated |
| Price | per token ($30 per million image output tokens); per picture depends on size and quality, estimated from the returned usage | 3.4¢ (1K), 5¢ (2K), 11¢ (4K), 34¢ (8K) |
| Also | transparent background, SVG output | — |

The `sunburst` CLI in agent-affordances already does the GPT Image call, size checks, markup,
cost estimate and receipt, plus a prompting guide. The app does not embed it (Python and `uv`
are not on a factory Mac); it ports the request, the checks and the receipt to Swift and ships
the guide as text.

## Shape

1. **One image client in ConceptCore.** `ImageModelClient` with two implementations, one per
   provider. One request type covers both jobs: a prompt, ordered input pictures (base first),
   an optional markup or mask, size, quality, background. One result type: the picture, its
   pixel size, and a receipt (model, prompt, inputs, settings, usage, estimated cost, request
   ID, seconds). Local checks refuse a size or option the chosen model does not take before
   anything is sent.
2. **One sheet, "Make or edit with AI".** Opened with the pictures of the place it was called
   from. It holds the prompt, the model, size or aspect, quality, a markup layer for models that
   take one, the cost estimate before sending, a live preview where the provider streams, and
   the result with Keep, Try again and Discard. Keep hands the picture back to the caller, which
   treats it like a picture the user just added.
3. **A prompt helper.** The user writes what they want in plain words; the app's existing prompt
   model can turn it into a prompt using the bundled guides (the Sunburst prompting guide, and a
   Nano Banana one). Optional per send; the prompt is always shown before it goes.
4. **Receipts travel with the picture.** A sidecar next to every kept picture, so the project
   can tell made or edited pictures from photographs, and a run can be repeated.

## Where it appears

| Area | Where | What it is for |
|---|---|---|
| RefPack building | Cast & World asset page, each picture's menu, the crop sheet | cut onto white, dress a neutral person in an outfit (the RefPack rules want outfits shown on a person), edit unwanted objects out of a location plate, make more views of a place, make a first picture for an asset that has none |
| Scene authoring | shot first and last frame sources, plates | a frame or plate made from a prompt plus the cast and place pictures; an edit of an approved frame for the other end of a shot |
| Shots blockouts | plate section, scene board | a plate made from the blockout's composition guide (the export package already writes one for an outside image model), plate edits |
| Adapter training | the training set's editor | remove distractions, fix a background or lighting, or anything else, with a warning that a face may change |

## Steps

Each step ships on its own and leaves the app working.

1. **Clients and receipts.** Both providers behind `ImageModelClient`, local size checks, cost
   estimates, receipts; tests on recorded responses; one live call per provider (cents).
2. **The sheet**, opened from one place: the Cast & World picture menu.
3. **RefPack prep actions** in Cast & World (white cut, outfit on a person, plate clean-up,
   extra views), each a preset prompt in the same sheet.
4. **Shot frames and plates** in scene authoring.
5. **Shots blockout plates** from the composition guide.
6. **Training set edits**, with the face warning.

## Owner decisions

1. **Faces in training pictures.** Decided 2026-12-11: edits are allowed anywhere in the
   training set, with a warning that an edit can change a face a little and work against a
   likeness adapter.
2. **Default model per job.** Decided 2026-12-11: the model is picked per job, mixing and
   matching. Some users have only a Gemini key, some only an OpenAI key, some both, so each job
   offers the models the user's keys reach, remembers the user's choice for that job, and never
   requires a particular provider.
3. **Marking made pictures.** Decided 2026-12-12: pictures that were made or edited by a model
   show a small mark on their thumbnail in the app, as well as keeping the receipt. The mark is
   in the app only; nothing is drawn into the picture or its exports.
4. **The pod's GPT Image node.** Keep it for cockpit runs, or retire it once shot frames and
   plates are made from the Mac?
