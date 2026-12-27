# Standalone H3 graphs

One ComfyUI graph for each specialised H3 function, to open in the ComfyUI UI by themselves. Each has an API file
(`*.api.json`, for the HTTP API) and a UI file (`*.ui.json`, drag it into ComfyUI). They use ComfyUI's own load and
save nodes, so the only custom packs they need are the ones named below.

| Graph | What it does | Custom nodes |
| --- | --- | --- |
| `h3_repair_inpaint` | Redraws a span of a finished clip under a mask, pins a corrected keyframe, pastes the span back. Picture outside the span, sound and length are untouched. | `ComfyUI-H3Forge` |
| `h3_viggle_swap` | Viggle Remake character swap: the source clip's shot, motion and sound, with one subject replaced by the figure in one or two painted frames. | `ComfyUI-Viggle-Remake` |
| `h3_viggle_edit` | Viggle Remake edit: the same, to remove or change something rather than swap a person. | `ComfyUI-Viggle-Remake` |
| `h3_viggle_continue` | The next segment of a long Remake: opens with the previous segment's last frames so the join has no cut. | `ComfyUI-Viggle-Remake` |
| `h3_generate_takes` | The cockpit's generate path from a text prompt: shot boxes in, finished takes out, with Sol, FETA and NAG on. | `ComfyUI-MMH3-ClipLoops`, `ComfyUI-H3Forge` |
| `h3_generate_from_frame` | The same, opening on a first frame you load. | same |
| `h3_generate_guided_span` | The same, with an anchor picture and anchor audio steering a span inside the take. | same |
| `h3_enhance_saved_takes` | Latent upscale, refine, RTX upscale and RIFE on takes already saved by a run. | `ComfyUI-MMH3-ClipLoops`, `ComfyUI-H3Forge` |
| `h3_assemble_takes` | Joins a run's saved takes into one scene file. | `ComfyUI-MMH3-ClipLoops` |
| `h3_dialogue_replace` | Replaces a line of dialogue in a saved take. | `ComfyUI-MMH3-ClipLoops` |
| `h3_upscale_placement` | RTX upscale of a placed clip, 2x. | `ComfyUI-MMH3-ClipLoops` |
| `h3_interpolate_placement` | RIFE 4.26 frame interpolation of a placed clip, 2x. | `ComfyUI-MMH3-ClipLoops` |

Every graph starts with an "About this graph" note, and its nodes sit in the same five groups: **Models**, **Inputs**,
**Prompt**, **Sampling**, **Output**. Those group names are the seams for folding a graph into the cockpit: the Models
group is the cockpit's model lane, Inputs/Prompt replace its station, Sampling and Output are the same everywhere.
Node ids are stable, and titles say what each node is for.

File and model names are the pod kit's. If a pod names a file differently, change it on the loader node. The prompts in
the Viggle graphs are blank templates in the six-section format (see `PROMPTING.md` in the Viggle/Viggle-Remake model
repository); the repair prompt is a one-line frame to fill in.

## Not here, and why

- Restyle (a Canny guide on a source take), shot pose and layout control (Fun ControlNet) and per-beat RefMods are not
  graphs we run now, so they are not built.
- RefPack building and RefPack-driven generation need the app's reference sets. The generate graphs set every reference
  to "(none)".
- The generate graphs use a neutral sample shot list. Replace it on the Shot Prompts node.

## Regenerating

The API files are written from `specs.py`. The UI files are exported by a real ComfyUI frontend, so widget order and
dynamic widgets are the frontend's own. Start a ComfyUI (CPU is enough; model and input files need not exist) with
`ComfyUI-H3Forge`, `ComfyUI-MMH3-ClipLoops` and `ComfyUI-Viggle-Remake` loaded, install Playwright for Node, then:

    NODE_PATH=$(npm root -g) python build_graphs.py --server http://127.0.0.1:8188

To check against a real pod instead, save its `/object_info` to a file and add `--object-info <file>`. That also
rewrites `node_schemas.json`, a trimmed copy of the node schemas (combo option lists are dropped, because on a pod they
are the owner's file names) that the offline test uses.

The export fails if any input in `specs.py` does not come back unchanged. It then writes the frontend's own form of the
API file, which adds defaults such as the video container's sub-options. `tests/test_standalone_graphs.py` checks that
the two file kinds describe the same graph.

## What was checked

- Every graph was checked against the `/object_info` of a running kit pod: all node classes exist, required inputs are
  present, link types match, numbers are in range. No errors. Nothing was queued on that pod.
- On ComfyUI 0.49 (frontend 1.62.3) on a CPU, with empty stand-in model files and short stand-in clips, ComfyUI's own
  prompt validation accepted the graphs; the only complaints were missing files and empty option lists. The Viggle node
  pack was represented by a schema-only stand-in copied from its `INPUT_TYPES`.
- `tests/test_standalone_graphs.py` keeps the API and UI files in step, checks the set of twelve, and re-checks each
  graph against `node_schemas.json` offline.
- Nothing was rendered, so no output has been looked at.
