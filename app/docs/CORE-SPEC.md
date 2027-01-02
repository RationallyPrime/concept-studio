# ConceptCore invariants

These rules apply to the window and native caption commands. Changes to accepted decisions follow
[the decision log](../../docs/ADR-LOG.md). The [tests](../Tests/ConceptCoreTests) supply examples.

## Project folder

- The same `job.yaml` must load, validate and round-trip through Swift in both clients. Keep
  snake_case wire keys. Preserve the distinction between an unmapped sample (`null`) and an
  invalid empty mapping. Reject unknown triggers, duplicate concepts and blank required locators.
- Keep credentials out of portable jobs. Resolve job-relative skill and profile paths beside
  the job. Resolve explicit CLI overrides from the calling directory.
- Resolve one skill and one target profile before inference. Use only the current sample’s
  mappings and approved media to construct its prompt. Treat triggers as user input.
- Pair each media stem with its caption (`.txt`) and response record (`.json`). Reject ambiguous
  collisions before writing. Never overwrite a human-final record. Skip existing captions unless
  overwrite was requested. Retain the reason for each skipped, failed or rejected sample.

## Inference

- Use the selected provider, model and billing route. Refuse unsupported configurations before
  sending data. Inject credentials through `KeyStore`. Only send the configured vLLM key to its
  authorised origin. A downloaded job cannot redirect credentials.
- [ModelList.json](../Sources/ConceptCore/Resources/ModelList.json) names our model for each job and says how to
  ask a model to think and what it takes in. It ships inside the app, so a new model arrives together with the code
  that asks it. It can also say which facts a job reads and how much of them fits, beside instructions in
  [JobInstructions](../Sources/ConceptCore/Resources/JobInstructions). Hosts, keys and billing routes stay in code. A started captioning run keeps its model.
- Validate the response schema. Match every mapped trigger as a whole token and reject
  unmapped triggers. Keep other caption wording under the profile’s control. A second trigger
  failure leaves a rejection record. Never publish that reply as an accepted caption.
- The optional critic returns `approved` and `notes`. Allow one revision and one recheck.
  A failed recheck stays rejected. Preserve the recorded outcome across cancellation and resume.
- A failure for one sample must not assign its text, cost or status to another. Keep concurrency
  bounded. Isolate shared mutable state. Respect cancellation before scheduling more work.

## Video route contract

- Preserve the approved training clip. A native video route sends that clip to a capable
  model. Refuse unsupported video before network access. Never silently switch to another
  provider, single image or shorter clip.
- The ChatGPT plan in the app uses an ordered contact sheet. It can establish visible changes,
  never speech, silence or precise timing between frames. Keep the original clip as the target.
  Unknown required sound stays unknown. Honour the job’s audio-training setting.
- The entire encoded video request, including retries and history, must be under 20 MiB.
  Reject an oversized request before transport.

## Hub data

- Match imagefolder metadata by relative `file_name`. Keep each caption and response
  attached to its source. Reject paths outside the destination and ambiguous file names.
- Verify private visibility before writing a job or captions. Preserve unselected rows,
  human edits and unrelated columns. Write nothing when there is no change.
- Keep credentials, personal reference folders and local working state out of the dataset.
  Surface failed verification and conflicting writes to the caller.

See [the job fixture](../Examples/job.example.yaml) and [training instructions](../Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/SKILL.md).
