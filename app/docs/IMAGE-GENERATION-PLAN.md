# Make or edit a picture inside ConceptStudio

The Mac calls the [OpenAI Images API](https://developers.openai.com/api/docs/guides/image-generation/)
or [Google Interactions API](https://ai.google.dev/gemini-api/docs/image-generation) directly.
Add an OpenAI API key, a Gemini API key or both in Settings. ChatGPT sign-in alone does
not enable the image APIs. Each job remembers the last model used for that purpose.
The separate [H3 Image…](manual/Manual.md#make-a-starting-picture-with-h3-image) route uses RunPod Serverless and accepts saved visual RefPacks.

## Make three views from one portrait

1. In **Cast & World**, open a character's picture menu and choose **Make or edit with AI…**.
   The picture currently on display becomes the base. Use the asset's own action to start
   with an empty sheet instead. Add files or pictures from other cast and location assets
   if needed. Confirm the order before sending.
2. Choose **Prep a reference → Full length**. Edit the direction and check the provider
   and estimated output cost. **Improve prompt…** optionally sends only text to the
   configured shot prompt model. Review or undo the rewrite before generating.
3. Generate. Compare alternatives in the strip, switch back to the base, or start another
   edit with **Use as base**. Keep the best picture. A kept picture is a separate asset
   picture. The original stays in place.
4. Repeat with **Profile** and **Three-quarter**. Each request uses the same original
   unless you change the base. Check likeness and body proportions, especially if the
   portrait did not show the entire body. Discard unwanted drafts and choose **Done**.
5. Review white cuts where required and choose **Build RefPack…** as usual. Generating
   these pictures uses the selected API. Building the pack is a separate compute job.

## Other entry points

| Where | What Keep does |
|---|---|
| Cast & World picture, empty asset or crop sheet | Adds a picture to the asset. Outfit and location presets can put clothing on a person or clean a plate. |
| Shot staging | Sets the selected first or last frame. **Edit first frame…** makes a last frame from the first. |
| Blockout plate section or scene board | Adds a new plate to the scene and selects it for the shot. A composition guide can supply the base. |
| Training set or media editor | Adds another training sample. Check for changes to the face before using it for likeness training. |

## What gets sent and saved

- **Sunburst and Flare** use GPT Image 2.6. Choose quality, frame shape and optionally a
  transparent background. Draw red markup on the base to guide a local edit. The app
  sends it as a separate PNG. A streamed preview cannot be kept as the final result.
- **Nano Banana 3** accepts a frame shape and a size from 1K to 8K. It receives the
  prompt and ordered image inputs with provider storage disabled in the request.
- Each Generate sends the current direction and selected pictures. The app normalizes
  references to PNG using the existing provider image limits. It never sends a whole
  project. The estimate before sending covers output only. Inputs, previews and reasoning
  can add to the bill. Cancelling after submission may still incur charges.
- A kept picture has a sibling file ending in `.ai.json`. It records the prompt, model,
  settings, ordered input names and hashes, markup if supplied, dimensions, time and
  available request and usage data. Treat this file as project material when sharing.
  The AI badge is a view overlay. The saved image has no badge burned in.
- Drafts stay in the sheet. Keeping a frame, plate or training sample closes the sheet.
  Cast & World keeps it open so you can add several views.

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
4. **The pod's GPT Image node.** Remains available for cockpit runs.
