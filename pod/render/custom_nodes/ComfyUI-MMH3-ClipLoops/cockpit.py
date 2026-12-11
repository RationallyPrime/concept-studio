"""Cockpit nodes: everything a run is set up with before the loops in __init__ do the work."""

import itertools
import json
import logging
import math
import re
import urllib.request
from pathlib import Path
from typing import Any

import comfy.samplers
import folder_paths
import nodes
from comfy_api.latest import io
from comfy_extras.nodes_minimax_h3 import MiniMaxH3SigmaShift, align_frame_count

from .canvas import grid_canvas
from .runs import write_json

Options = io.Custom("MMH3_OPTIONS")
FIELD_LABEL = re.compile(
    r"^\s*(integrated_multimodal_description|overall_soundscape|non_diegetic_music)\s*:\s*",
    re.MULTILINE,
)
ALIGNMENT_LINE = re.compile(
    r"\s*(For the target video, at |How the reference pictures align with the target video)"
)
# Winners of the 2026-10-31 blind turbo bake-off, both run at euler/simple with sigma shift 12/3.
TURBO_4 = "MiniMax H3/speed/Iwannapose/minimax_h3_pdmd_4nfe_comfyui_v6.safetensors"
TURBO_8 = "MiniMax H3/speed/Kijai/MiniMax-H3-FL2VA-Acc-8Step_pruned_comfy.safetensors"
# Comfy-Org's Pika H3 Flex Ref2VA turbo LoRA, run as their template does: strength 1, lcm, BasicGuider (CFG 1, no
# negative), the model's own shift, and this 6-step schedule.
PIKA_FLEX = "MiniMax H3/speed/pika_h3_flex_ref2va_v1_bf16.safetensors"
PIKA_FLEX_SIGMAS = "1.0, 0.972973, 0.923077, 0.8, 0.571429, 0.333333, 0.0"
# Shapes for Shot settings. Each is a shape (its nominal 1 MP canvas gives the ratio); megapixels sets the area and
# grid_canvas turns the two into a size on H3's 32-pixel grid: 1 MP at 9:16 is 768x1344, 0.5 MP is 512x928.
ASPECT_RATIOS = {
    "9:16": (864, 1536),
    "16:9": (1536, 864),
    "1:1": (1024, 1024),
    "4:3": (1152, 864),
    "3:4": (864, 1152),
    "21:9": (1536, 640),
    "≈720p": (1280, 704),
}
# Saved graphs named a size, not a shape, before 2026-11-13; the frontend renames them. The ≈9:16 and ≈16:9 shapes went
# away when every shape began using the 32-pixel grid size nearest its megapixels.
RENAMED_ASPECT_RATIOS = {
    "9:16 · 768×1344": "9:16",
    "9:16 · 864×1536": "9:16",
    "≈9:16 · 544×960": "9:16",
    "≈9:16": "9:16",
    "16:9 · 1344×768": "16:9",
    "16:9 · 1536×864": "16:9",
    "≈16:9": "16:9",
    "1:1 · 1024×1024": "1:1",
    "4:3 · 1152×864": "4:3",
    "3:4 · 864×1152": "3:4",
    "21:9 · 1536×640": "21:9",
    "≈720p · 1280×704": "≈720p",
}
RTX_VSR_TARGET = "RTX Video Super Resolution · target size"
VSR_QUALITIES = [
    "LOW",
    "MEDIUM",
    "HIGH",
    "ULTRA",
    "HIGHBITRATE_LOW",
    "HIGHBITRATE_MEDIUM",
    "HIGHBITRATE_HIGH",
    "HIGHBITRATE_ULTRA",
]


class AnyType(str):
    def __ne__(self, other):
        return False


ANY = AnyType("*")


def preferred(options, wanted):
    return wanted if wanted in options else (options[0] if options else wanted)


def seconds_to_frames(seconds):
    return align_frame_count(max(5, round(seconds * 24)))


def shape_option(name):
    """A Shot settings shape with its own megapixels, a free number for every shape. The size is the 32-pixel grid
    size nearest that area at the shape; the readout shows it."""
    tooltip = (
        "Canvas area, such as 1.0 for a 9:16 768×1344. The long side is sqrt(area × long/short) rounded to the "
        "nearest multiple of 32, the short side follows from it, so the size is within a few percent of the "
        "shape. The readout shows the size and its real megapixels."
    )
    return io.DynamicCombo.Option(
        name,
        [io.Float.Input("megapixels", default=0.5, min=0.1, max=4.0, step=0.05, tooltip=tooltip)],
    )


# Prompts -----------------------------------------------------------------------------------------------------


def split_fields(text):
    """A shot box may carry its own soundscape or music; text before any label is the description."""
    parts = FIELD_LABEL.split(text)
    fields = {"integrated_multimodal_description": parts[0].strip()}
    for name, value in zip(parts[1::2], parts[2::2], strict=False):
        fields[name] = value.strip()
    return fields


def join_nonempty(parts, separator):
    return separator.join(part.strip() for part in parts if part and part.strip())


def split_alignment(description):
    """H3's keyframe alignment line (I2VA 'For the target video, at …', FL2VA/L2VA 'How the reference pictures
    align …') goes above the description field label, not inside it. Leading lines of either kind are lifted out."""
    lines = description.split("\n")
    lead = []
    while lines and (ALIGNMENT_LINE.match(lines[0]) or (lead and not lines[0].strip())):
        lead.append(lines.pop(0))
    return "\n".join(lead).strip(), "\n".join(lines).strip()


def compose_prompt(
    text, style="", trigger_words="", soundscape="", music="", hoist=True, complete=False
):
    """Style and LoRA triggers open the description field; shared sound and music apply unless the shot overrides.
    A keyframe alignment line at the top of the box is placed ahead of the field label, as H3's native format has it.
    hoist=False keeps it inside the field, for the Ref2VA one take, whose format has no alignment line."""
    fields = split_fields(text)
    if hoist:
        alignment, body = split_alignment(fields["integrated_multimodal_description"])
    else:
        alignment, body = "", fields["integrated_multimodal_description"]
    prefix = join_nonempty([trigger_words.strip(" ,"), style], ", ").rstrip(" ,.")
    description = join_nonempty([prefix + "." if prefix else "", body], " ")
    blocks = ([alignment] if alignment else []) + [
        f"integrated_multimodal_description: {description}"
    ]
    sound = fields.get("overall_soundscape") or soundscape.strip()
    score = fields.get("non_diegetic_music") or music.strip()
    if sound or complete:
        blocks.append(f"overall_soundscape: {sound}".rstrip())
    if score or complete:
        blocks.append(f"non_diegetic_music: {score}".rstrip())
    return "\n\n".join(blocks)


def format_prompt_file(prompt_set, shots, clips=()):
    """The same sectioned text the frontend's Load/Save prompts reads and writes."""
    parts = [
        f"=== {key} ===\n{prompt_set[key].strip()}"
        for key in ("style", "soundscape", "music", "negative")
        if (prompt_set.get(key) or "").strip()
    ]
    for shot in shots:
        if not shot["text"]:
            continue
        extra = "".join(
            f" · {item}"
            for item in [
                f"seed {shot['seed_offset']:+d}" if shot["seed_offset"] else "",
                f"{shot['seconds']:g} s" if shot["seconds"] else "",
            ]
            if item
        )
        parts.append(f"=== shot {shot['index']}{extra} ===\n{shot['text']}")
        if shot.get("own_negative"):
            parts.append(f"=== negative {shot['index']} ===\n{shot['own_negative']}")
    for record in clips:
        if record.get("take"):
            encoded = [
                (beat["index"], beat["prompt"])
                for beat in record["take"]["beats"]
                if beat["prompt"].startswith("subject_definitions:")
            ]
        elif record.get("references") and record["prompt"].startswith("subject_definitions:"):
            encoded = [(record["index"], record["prompt"])]
        else:
            encoded = []
        parts.extend(f"=== encoded shot {index} ===\n{text}" for index, text in encoded)
    return "\n\n".join(parts) + "\n"


class MMH3ShotPrompts:
    """One box per shot, or per beat in a one take (drawn by the frontend from shots_json), composed into H3's structured fields. Each box has
    an optional text_N socket: linked text replaces the box's text and is written back into the box. How many shots
    to make is shot_count on MMH3LongTake.

    Each shot also has a negative box, and its negative travels with its positive in the shots output. Generate
    encodes it and guides that shot, or that window of a one take, with it through the H3 Forge NAG node on the
    model line, which holds every guidance setting. H3 samples at CFG 1, so without that node a negative cannot act."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "first_shot": (
                    "INT",
                    {
                        "default": 1,
                        "min": 0,
                        "max": 10000,
                        "tooltip": "0 continues after the last shot saved in the run.",
                    },
                ),
                "style": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": "Style for every shot, placed at the start of the description.",
                    },
                ),
                "soundscape": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": "overall_soundscape for every shot (a shot can override it).",
                    },
                ),
                "music": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": "non_diegetic_music for every shot (a shot can override it).",
                    },
                ),
                "shots_json": ("STRING", {"default": "[]"}),
            },
            "optional": {
                "trigger_words": ("STRING", {"forceInput": True}),
                "negative": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": (
                            "Negative prompt for every shot whose own negative box is empty. Negatives act through an H3 Forge "
                            "NAG node on the model line into Generate; it holds the strength and every other setting."
                        ),
                    },
                ),
                # Both last, so graphs saved before them keep their widget values in place.
                "draft": (
                    "MMH3_DRAFT",
                    {
                        "tooltip": (
                            "From the prompt writer's draft output. A new draft fills the boxes from first_shot on, and the "
                            "soundscape and music, once; edit them afterwards and your edits are kept until "
                            "the writer writes something new."
                        )
                    },
                ),
                "draft_applied": (
                    "STRING",
                    {
                        "default": "",
                        "tooltip": "Set by the cockpit: the draft already in the boxes.",
                    },
                ),
                # Socket only: the cockpit writes the sections itself. The app sends its own, which are then used as
                # written and no model is called on the pod.
                "reference_sections": (
                    "STRING",
                    {
                        "forceInput": True,
                        "tooltip": "Reference sections written elsewhere; when set, Generate uses them as written.",
                    },
                ),
            },
        }

    RETURN_TYPES = ("MMH3_SHOTS", "STRING")
    RETURN_NAMES = ("shots", "prompts")
    FUNCTION = "compose"
    CATEGORY = "MMH3/Cockpit"

    @staticmethod
    def entries(shots_json):
        try:
            entries = json.loads(shots_json or "[]")
        except json.JSONDecodeError as error:
            raise ValueError(f"shots_json is not valid JSON: {error}") from error
        return entries if isinstance(entries, list) else []

    def compose(
        self,
        first_shot,
        style,
        soundscape,
        music,
        shots_json,
        trigger_words="",
        negative="",
        draft=None,
        draft_applied="",
        reference_sections="",
        **inputs,
    ):
        entries = [entry or {} for entry in self.entries(shots_json)]
        fresh = None
        if draft and draft.get("id") and draft["id"] != draft_applied:
            # A new draft: its texts go in the boxes this run, and the frontend writes them there for good.
            start = draft.get("first_shot", max(1, first_shot))
            entries += [{}] * (start - 1 + len(draft.get("shots", [])) - len(entries))
            for offset, text in enumerate(draft.get("shots", [])):
                entries[start - 1 + offset] = {**entries[start - 1 + offset], "text": text}
            soundscape = draft.get("soundscape") or soundscape
            music = draft.get("music") or music
            fresh = {
                "id": draft["id"],
                "start": start,
                "shots": list(draft.get("shots", [])),
                "soundscape": soundscape,
                "music": music,
            }
        shared_negative = (negative or "").strip()
        linked = {
            int(name[5:]): (value or "").strip()
            for name, value in inputs.items()
            if re.fullmatch(r"text_\d+", name) and value is not None
        }
        entries += [{}] * (max(linked, default=0) - len(entries))
        trigger_words = trigger_words or ""
        shots, preview = [], []
        for index, entry in enumerate(entries, 1):
            text = linked[index] if index in linked else (entry.get("text") or "").strip()
            prompt = compose_prompt(text, style, trigger_words, soundscape, music) if text else ""
            # A Ref2VA one take reads the description without a hoisted alignment line (takes.reference_prompts).
            inline = (
                compose_prompt(
                    text, style, trigger_words, soundscape, music, hoist=False, complete=True
                )
                if text
                else ""
            )
            own_negative = (entry.get("negative") or "").strip()
            shots.append(
                {
                    "index": index,
                    "text": text,
                    "prompt": prompt,
                    "inline_prompt": inline,
                    "seed_offset": int(entry.get("seed_offset") or 0),
                    "seconds": float(entry.get("seconds") or 0),
                    "own_negative": own_negative,
                    "negative": own_negative or shared_negative,
                    **(
                        {"refpack_labels": entry["refpack_labels"]}
                        if "refpack_labels" in entry
                        else {}
                    ),
                }
            )
        for shot in shots:
            preview.append(
                f"── shot {shot['index']} ──\n{shot['prompt'] or '(empty)'}"
                + (f"\n\nnegative: {shot['negative']}" if shot["negative"] else "")
            )
        prompt_set = {
            "style": style,
            "soundscape": soundscape,
            "music": music,
            "trigger_words": trigger_words,
            "negative": shared_negative,
        }
        return {
            "ui": {
                "mmh3_linked_text": [
                    {"shot": index, "text": text} for index, text in sorted(linked.items())
                ],
                **({"mmh3_draft": [fresh]} if fresh else {}),
            },
            "result": (
                {
                    "shots": shots,
                    "prompt_set": prompt_set,
                    "first_shot": first_shot,
                    "draft": draft,
                    "reference_sections": (reference_sections or "").strip(),
                },
                "\n\n".join(preview) or "(no shot prompts yet)",
            ),
        }


# Settings ----------------------------------------------------------------------------------------------------


class MMH3ShotSettings(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="MMH3ShotSettings",
            display_name="MMH3 • Shot settings",
            category="MMH3/Cockpit",
            description=(
                "Canvas shape and shot length; megapixels is a free number that sets the size. The size is the "
                "nearest multiple of 32 to sqrt(area × shape), long side first: 1.0 MP gives 768×1344 at 9:16, "
                "0.5 gives 512×928. 32 is H3's grid (16x VAE, 2x2 patches). The result is within a few percent "
                "of the shape, so a start key of the exact shape is rescaled slightly to fit. The turbo LoRAs "
                "are trained at 768p."
            ),
            inputs=[
                io.DynamicCombo.Input(
                    "aspect_ratio",
                    options=[
                        *[shape_option(name) for name in ASPECT_RATIOS],
                        io.DynamicCombo.Option(
                            "custom",
                            [
                                io.Int.Input("width", default=1344, min=256, max=4096, step=32),
                                io.Int.Input("height", default=768, min=256, max=4096, step=32),
                            ],
                        ),
                    ],
                ),
                io.Float.Input(
                    "seconds",
                    default=15.0,
                    min=0.2,
                    max=150.0,
                    step=0.1,
                    tooltip=(
                        "Shot length at 24 fps, snapped up to the 17k+5 frame grid. H3 is trained on about 5-15 s."
                    ),
                ),
                Options.Input(
                    "options",
                    optional=True,
                    tooltip=(
                        "The cockpit options wire. Passed through with the size and length added, so Generate and the "
                        "prompt writer read them from it and need no separate wires."
                    ),
                ),
            ],
            outputs=[
                io.Int.Output(display_name="width"),
                io.Int.Output(display_name="height"),
                io.Int.Output(display_name="frames_per_shot"),
                # Last, so links saved from graphs before it keep their output slots.
                io.Float.Output(
                    display_name="seconds",
                    tooltip=(
                        "The seconds set here, for the prompt writer's seconds input, so shot length is set in "
                        "one place."
                    ),
                ),
                # Last again, for the same reason.
                Options.Output(display_name="options"),
            ],
        )

    @classmethod
    def execute(cls, aspect_ratio, seconds, options=None) -> io.NodeOutput:
        name = RENAMED_ASPECT_RATIOS.get(aspect_ratio["aspect_ratio"], aspect_ratio["aspect_ratio"])
        if name in ASPECT_RATIOS:
            width, height = grid_canvas(*ASPECT_RATIOS[name], float(aspect_ratio["megapixels"]))
        else:
            width, height = aspect_ratio["width"], aspect_ratio["height"]
        frames = seconds_to_frames(seconds)
        carried = {
            **(options or {}),
            "width": width,
            "height": height,
            "frames_per_shot": frames,
            "seconds": seconds,
        }
        return io.NodeOutput(width, height, frames, seconds, carried)


NO_LORA = "None"
SAME_AS_GENERATION = "same as generation"
BUILT_IN_PRESETS = ("Turbo 4-step", "Turbo 8-step", "Pika Flex 6-step", "Full 30-step", "Custom")
PRESET_NAME = re.compile(r"[\w .+()-]{1,60}")
# What a saved preset holds, with the values Custom opens on.
PRESET_DEFAULTS = {
    "lora": NO_LORA,
    "strength": 1.0,
    "shift_video": 12.0,
    "shift_audio": 3.0,
    "steps": 30,
    "refine_steps": 8,
    "sampler": "euler",
    "scheduler": "simple",
    "sigmas": "",
    "refine_sampler": SAME_AS_GENERATION,
    "refine_scheduler": SAME_AS_GENERATION,
    "refine_denoise": 0.25,
}


def lora_names():
    return folder_paths.get_filename_list("loras")


def listed(options, value):
    """A saved preset keeps its value in the list on a machine without it, so the run stops with an error instead of
    quietly rendering with something else."""
    return options if value in options else [*options, value]


def lora_inputs(options, lora, strength=1.0, shift_video=12.0, shift_audio=3.0):
    return [
        io.Combo.Input("lora", options=options, default=lora),
        io.Float.Input("strength", default=strength, min=-4.0, max=4.0, step=0.01),
        io.Float.Input("shift_video", default=shift_video, min=0.0, max=100.0, step=0.1),
        io.Float.Input("shift_audio", default=shift_audio, min=0.0, max=100.0, step=0.1),
    ]


def sampling_inputs(steps, refine_steps, sampler="euler", scheduler="simple"):
    return [
        io.Int.Input("steps", default=steps, min=1, max=1000),
        io.Int.Input("refine_steps", default=refine_steps, min=1, max=1000),
        io.Combo.Input(
            "sampler", options=listed(comfy.samplers.SAMPLER_NAMES, sampler), default=sampler
        ),
        io.Combo.Input(
            "scheduler",
            options=listed(comfy.samplers.SCHEDULER_NAMES, scheduler),
            default=scheduler,
        ),
    ]


def refine_inputs(sampler=SAME_AS_GENERATION, scheduler=SAME_AS_GENERATION, denoise=0.25):
    """Last on the node, so graphs saved before these existed still line up."""
    samplers = [SAME_AS_GENERATION, *comfy.samplers.SAMPLER_NAMES]
    schedulers = [SAME_AS_GENERATION, *comfy.samplers.SCHEDULER_NAMES]
    return [
        io.Combo.Input("refine_sampler", options=listed(samplers, sampler), default=sampler),
        io.Combo.Input(
            "refine_scheduler", options=listed(schedulers, scheduler), default=scheduler
        ),
        io.Float.Input(
            "refine_denoise",
            default=denoise,
            min=0.0,
            max=1.0,
            step=0.01,
            tooltip=(
                "Cuts the end off the schedule, so one value starts from very different noise on different schedulers. "
                "Re-tune it when you change the scheduler."
            ),
        ),
    ]


def preset_inputs(steps, refine_steps, lora=None, shift_video=12.0, sampler="euler", sigmas=None):
    loras = lora_names()
    inputs = lora_inputs(loras, preferred(loras, lora), shift_video=shift_video) if lora else []
    inputs += sampling_inputs(steps, refine_steps, sampler)
    if sigmas:
        inputs.append(
            io.String.Input(
                "sigmas",
                default=sigmas,
                tooltip=(
                    "The adapter's own schedule, highest first. It replaces steps and scheduler for generation."
                ),
            )
        )
    return inputs + refine_inputs()


def custom_inputs(
    lora=NO_LORA,
    strength=1.0,
    shift_video=12.0,
    shift_audio=3.0,
    steps=30,
    refine_steps=8,
    sampler="euler",
    scheduler="simple",
    sigmas="",
    refine_sampler=SAME_AS_GENERATION,
    refine_scheduler=SAME_AS_GENERATION,
    refine_denoise=0.25,
):
    """Custom and saved presets show every setting, with the LoRA optional."""
    return [
        *lora_inputs(
            listed([NO_LORA, *lora_names()], lora), lora, strength, shift_video, shift_audio
        ),
        *sampling_inputs(steps, refine_steps, sampler, scheduler),
        io.String.Input(
            "sigmas",
            default=sigmas,
            tooltip=(
                "Optional manual schedule, highest first, e.g. 1.0, 0.972973, 0.923077, 0.8, 0.571429, "
                "0.333333, 0.0. When set it replaces steps and scheduler for generation."
            ),
        ),
        *refine_inputs(refine_sampler, refine_scheduler, refine_denoise),
    ]


def parse_sigmas(text):
    """A manual schedule such as '1.0, 0.97, 0.92, 0.8, 0.57, 0.33, 0.0', or None when the field is empty."""
    try:
        sigmas = [float(value) for value in re.split(r"[,\s]+", text.strip()) if value]
    except ValueError as error:
        raise ValueError(
            f'Manual sigmas must be numbers separated by commas or spaces, not "{text}".'
        ) from error
    if not sigmas:
        return None
    if (
        len(sigmas) < 2
        or not all(map(math.isfinite, sigmas))
        or any(b > a for a, b in itertools.pairwise(sigmas))
    ):
        raise ValueError(
            f'Manual sigmas need at least two finite values, highest first, never rising: "{text}".'
        )
    return sigmas


def presets_file():
    """In ComfyUI's user folder, which the pod kit's sync pushes to the kit and restores on every pod."""
    return Path(folder_paths.get_user_directory()) / "default" / "mmh3" / "speed-presets.json"


def saved_presets():
    """Name to settings. A damaged file is logged and ignored, so it can't take the node or the graph down."""
    try:
        presets = json.loads(presets_file().read_text())
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as error:
        logging.warning(f"MMH3: ignoring saved speed presets: {error}")
        return {}
    return presets if isinstance(presets, dict) else {}


def clean_preset(values):
    """Exactly the settings a preset holds, in their proper types. Presets without a LoRA or shift get Custom's."""
    merged = {
        **PRESET_DEFAULTS,
        **{key: value for key, value in values.items() if key in PRESET_DEFAULTS},
    }
    try:
        clean: dict[str, Any] = {
            key: type(default)(merged[key]) for key, default in PRESET_DEFAULTS.items()
        }
    except (TypeError, ValueError) as error:
        raise ValueError(f"A speed preset holds a value of the wrong type: {error}") from error
    if not (1 <= clean["steps"] <= 1000 and 1 <= clean["refine_steps"] <= 1000):
        raise ValueError("Steps must be between 1 and 1000.")
    if not 0 <= clean["refine_denoise"] <= 1:
        raise ValueError("Refine denoise must be between 0 and 1.")
    parse_sigmas(clean["sigmas"])
    return clean


def save_speed_preset(name, values):
    name = str(name).strip()
    if not PRESET_NAME.fullmatch(name):
        raise ValueError("A preset name takes 1 to 60 letters, numbers, spaces and . + ( ) _ -")
    if name.casefold() in {built_in.casefold() for built_in in BUILT_IN_PRESETS}:
        raise ValueError(f'"{name}" is a built-in preset. Choose another name.')
    clean = clean_preset(values)
    path = presets_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    write_json(path, {**saved_presets(), name: clean})
    return name


def delete_speed_preset(name):
    presets = saved_presets()
    if name not in presets:
        raise ValueError(f'No saved preset is called "{name}".')
    del presets[name]
    write_json(presets_file(), presets)


def saved_options():
    options = []
    for name, values in sorted(saved_presets().items(), key=lambda item: item[0].casefold()):
        if name in BUILT_IN_PRESETS:
            continue
        try:
            options.append(io.DynamicCombo.Option(name, custom_inputs(**clean_preset(values))))
        except (AttributeError, ValueError) as error:
            logging.warning(f'MMH3: skipping saved speed preset "{name}": {error}')
    return options


def refine_choice(preset, key):
    chosen = preset[f"refine_{key}"]
    return preset[key] if chosen == SAME_AS_GENERATION else chosen


def model_request(model, options, choice):
    """The lazy inputs a cockpit node with a dynamic combo still needs, given that combo's resolved value."""
    # Validate-only runs never sample, so they never load or patch the model. Nor does a choice execute will refuse.
    return (
        []
        if (options or {}).get("validate_only") or model is not None or choice is None
        else ["model"]
    )


class MMH3SpeedPreset(io.ComfyNode):
    """One place for speed: the turbo LoRA, its sigma shift and the step counts for generation and refinement.

    Custom shows every setting with the LoRA optional. As it opens it runs like Full 30-step: no LoRA, and the
    base model's own shift of 12/3. Its manual sigmas, when set, replace steps and scheduler for generation, for
    adapters that ship their own schedule; refinement keeps the scheduler. Refinement follows generation's sampler
    and scheduler unless it is given its own. Presets saved by name open like Custom with their settings filled in."""

    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="MMH3SpeedPreset",
            display_name="MMH3 • Speed preset",
            category="MMH3/Cockpit",
            inputs=[
                io.Model.Input("model", lazy=True),
                Options.Input("options"),
                io.DynamicCombo.Input(
                    "preset",
                    options=[
                        io.DynamicCombo.Option("Turbo 4-step", preset_inputs(4, 3, TURBO_4)),
                        io.DynamicCombo.Option("Turbo 8-step", preset_inputs(8, 4, TURBO_8)),
                        io.DynamicCombo.Option(
                            "Pika Flex 6-step",
                            preset_inputs(6, 3, PIKA_FLEX, sampler="lcm", sigmas=PIKA_FLEX_SIGMAS),
                        ),
                        io.DynamicCombo.Option("Full 30-step", preset_inputs(30, 8)),
                        io.DynamicCombo.Option("Custom", custom_inputs()),
                        *saved_options(),
                    ],
                ),
            ],
            outputs=[io.Model.Output(display_name="model"), Options.Output(display_name="options")],
        )

    @classmethod
    def check_lazy_status(cls, model=None, options=None, preset=None, **kwargs):
        return model_request(model, options, preset)

    @classmethod
    def execute(cls, model, options, preset=None) -> io.NodeOutput:
        # ComfyUI drops an unknown dynamic combo value without a validation error.
        if preset is None:
            raise ValueError(
                "This graph uses a saved speed preset that is not on this machine. Pick a preset from "
                "the Speed preset node's list."
            )
        sigmas = parse_sigmas(preset.get("sigmas", ""))
        if model is not None and preset.get("lora", NO_LORA) != NO_LORA:
            model = nodes.LoraLoaderModelOnly().load_lora_model_only(
                model, preset["lora"], preset["strength"]
            )[0]
        if model is not None and "shift_video" in preset:
            model = MiniMaxH3SigmaShift.execute(
                model, preset["shift_video"], preset["shift_audio"]
            )[0]
        return io.NodeOutput(
            model,
            {
                **options,
                "speed_preset": preset["preset"],
                "generation_sigmas": sigmas,
                "generation_steps": len(sigmas) - 1 if sigmas else preset["steps"],
                "generation_sampler": preset["sampler"],
                "generation_scheduler": preset["scheduler"],
                "refine_steps": preset["refine_steps"],
                "refine_sampler": refine_choice(preset, "sampler"),
                "refine_scheduler": refine_choice(preset, "scheduler"),
                "refine_denoise": preset["refine_denoise"],
            },
        )


def vram_inputs(feedforward, heads, tile, offload_text):
    return [
        io.Int.Input(
            "feedforward_chunks",
            default=feedforward,
            min=1,
            max=64,
            tooltip="1 turns chunking off.",
        ),
        io.Int.Input(
            "attention_head_chunks", default=heads, min=1, max=56, tooltip="1 turns chunking off."
        ),
        io.Boolean.Input(
            "tiled_vae",
            default=True,
            tooltip="Decode in tiles. Keep it on if decoding runs out of memory.",
        ),
        io.Int.Input("tile_size", default=tile, min=64, max=4096, step=32),
        io.Int.Input("tile_overlap", default=64, min=0, max=256, step=32),
        io.Int.Input("temporal_size", default=64, min=8, max=4096, step=4),
        io.Int.Input("temporal_overlap", default=8, min=4, max=256, step=4),
        io.Boolean.Input("offload_text_encoder", default=offload_text),
        io.Boolean.Input("clear_allocator", default=True),
    ]


class MMH3VRAMProfile(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="MMH3VRAMProfile",
            display_name="MMH3 • VRAM profile",
            category="MMH3/Cockpit",
            description="Memory savers for the card the pod has. Chunking saves memory at some cost in speed.",
            inputs=[
                io.Model.Input("model", lazy=True),
                Options.Input("options"),
                io.DynamicCombo.Input(
                    "profile",
                    options=[
                        io.DynamicCombo.Option("32 GB · RTX 5090", vram_inputs(2, 4, 512, True)),
                        io.DynamicCombo.Option(
                            "96 GB · RTX PRO 6000", vram_inputs(1, 1, 1024, False)
                        ),
                    ],
                ),
            ],
            outputs=[io.Model.Output(display_name="model"), Options.Output(display_name="options")],
        )

    @classmethod
    def check_lazy_status(cls, model=None, options=None, profile=None, **kwargs):
        return model_request(model, options, profile)

    @classmethod
    def execute(cls, model, options, profile) -> io.NodeOutput:
        if model is not None and profile["feedforward_chunks"] > 1:
            model = nodes.NODE_CLASS_MAPPINGS["MiniMaxChunkFeedForward"].execute(
                model, profile["feedforward_chunks"], 4096
            )[0]
        if model is not None and profile["attention_head_chunks"] > 1:
            model = nodes.NODE_CLASS_MAPPINGS["MiniMaxLowVRAMAttention"].execute(
                model, profile["attention_head_chunks"]
            )[0]
        keys = (
            "tiled_vae",
            "tile_size",
            "tile_overlap",
            "temporal_size",
            "temporal_overlap",
            "offload_text_encoder",
            "clear_allocator",
        )
        return io.NodeOutput(
            model,
            {**options, "vram_profile": profile["profile"], **{key: profile[key] for key in keys}},
        )


def vsr_quality():
    return io.Combo.Input(
        "quality",
        options=VSR_QUALITIES,
        default="ULTRA",
        tooltip=("HIGHBITRATE modes suit clean sources and need the VFX nodes 0.2 or later."),
    )


class MMH3EnhanceSettings(io.ComfyNode):
    """Enhance runs latent upscale, refine, decode, then pixel upscale, interpolation and HDR, in that order."""

    @classmethod
    def define_schema(cls):
        latent_models = folder_paths.get_filename_list("latent_upscale_models")
        diffusion = folder_paths.get_filename_list("diffusion_models")
        vaes = folder_paths.get_filename_list("vae")
        interpolators = folder_paths.get_filename_list("frame_interpolation")
        hdr = [
            io.Int.Input("contrast", default=100, min=0, max=200),
            io.Int.Input("saturation", default=100, min=0, max=200),
            io.Int.Input("middle_gray", default=50, min=10, max=100),
            io.Int.Input(
                "luminance",
                default=650,
                min=400,
                max=2000,
                tooltip="Target peak luminance in nits.",
            ),
            io.Boolean.Input("debanding", default=True),
        ]
        return io.Schema(
            node_id="MMH3EnhanceSettings",
            display_name="MMH3 • Enhance settings",
            category="MMH3/Cockpit",
            inputs=[
                Options.Input("options"),
                io.Boolean.Input(
                    "refine",
                    default=True,
                    tooltip=(
                        "A low-denoise H3 pass at the upscaled size. Its steps, sampler, scheduler and denoise are on the "
                        "Speed preset."
                    ),
                ),
                io.DynamicCombo.Input(
                    "latent_upscale",
                    tooltip="Before refinement, so refinement runs at this size.",
                    options=[
                        io.DynamicCombo.Option("off", []),
                        io.DynamicCombo.Option(
                            "H3 latent 3D",
                            [
                                io.Combo.Input(
                                    "model",
                                    options=latent_models,
                                    default=preferred(
                                        latent_models,
                                        "minimax_h3_latent_upscaler_3d_conv_v1_fp16.safetensors",
                                    ),
                                ),
                                io.Float.Input(
                                    "scale",
                                    default=1.5,
                                    min=1.0,
                                    max=4.0,
                                    step=0.05,
                                    tooltip=(
                                        "Snapped to the nearest step that keeps the canvas exactly in shape, rounding down when it "
                                        "can: from 576×1024, ×1.35-1.5 gives ×1.5 (864×1536) and ×2 gives 1152×2048. A scale with "
                                        "no exact size within about 15% is used as set."
                                    ),
                                ),
                                io.Boolean.Input("offload", default=True),
                            ],
                        ),
                    ],
                ),
                io.DynamicCombo.Input(
                    "pixel_upscale",
                    tooltip="After decoding, on finished frames.",
                    options=[
                        io.DynamicCombo.Option("off", []),
                        io.DynamicCombo.Option(
                            "SeedVR2",
                            [
                                io.Combo.Input(
                                    "dit",
                                    options=diffusion,
                                    default=preferred(
                                        diffusion, "seedvr2_7b_int8_convrot.safetensors"
                                    ),
                                ),
                                io.Combo.Input(
                                    "vae",
                                    options=vaes,
                                    default=preferred(vaes, "seedvr2_ema_vae_fp16.safetensors"),
                                ),
                                io.Float.Input("scale", default=2.0, min=1.0, max=4.0, step=0.05),
                                io.Combo.Input(
                                    "color_correction",
                                    options=["lab", "wavelet", "adain", "none"],
                                    default="lab",
                                ),
                                io.Int.Input("seed", default=0, min=0, max=0xFFFFFFFFFFFFFFFF),
                                io.Boolean.Input(
                                    "chunked",
                                    default=False,
                                    tooltip="Split the latent in time to save memory.",
                                ),
                                io.Int.Input("temporal_overlap", default=0, min=0, max=64),
                            ],
                        ),
                        io.DynamicCombo.Option(
                            "RTX Video Super Resolution",
                            [
                                io.Float.Input("scale", default=2.0, min=1.0, max=4.0, step=0.05),
                                vsr_quality(),
                            ],
                        ),
                        io.DynamicCombo.Option(
                            RTX_VSR_TARGET,
                            [
                                io.Int.Input(
                                    "width",
                                    default=1080,
                                    min=64,
                                    max=8192,
                                    step=8,
                                    tooltip=(
                                        "The finished size, whatever the steps before it did. A different shape is stretched, "
                                        "as 768×1344 to 1080×1920 is by about 1.6%; 864×1536 to 1080×1920 is exact. Frames already past this size are resized "
                                        "with Lanczos instead of RTX."
                                    ),
                                ),
                                io.Int.Input("height", default=1920, min=64, max=8192, step=8),
                                vsr_quality(),
                            ],
                        ),
                    ],
                ),
                io.DynamicCombo.Input(
                    "interpolation",
                    options=[
                        io.DynamicCombo.Option("off", []),
                        io.DynamicCombo.Option(
                            "RIFE / FILM",
                            [
                                io.Combo.Input(
                                    "model",
                                    options=interpolators,
                                    default=preferred(interpolators, "rife_v4.26.safetensors"),
                                ),
                                io.Int.Input("multiplier", default=2, min=2, max=16),
                            ],
                        ),
                        io.DynamicCombo.Option(
                            "RTX Frame Generation",
                            [
                                io.Int.Input("multiplier", default=2, min=2, max=16),
                                io.Combo.Input(
                                    "mode", options=["LOW", "MEDIUM", "HIGH"], default="MEDIUM"
                                ),
                                io.Boolean.Input(
                                    "shot_change_detection",
                                    default=True,
                                    tooltip=(
                                        "Leaves hard cuts alone instead of blending across them. RTX 40 series or later."
                                    ),
                                ),
                            ],
                        ),
                    ],
                ),
                io.Boolean.Input(
                    "trim_interpolation_pad",
                    default=True,
                    tooltip=(
                        "Interpolation returns (N-1)×M+1 frames. On keeps that; off repeats the last frame to fill N×M."
                    ),
                ),
                io.DynamicCombo.Input(
                    "hdr",
                    tooltip="RTX Video HDR, written as 10-bit HEVC.",
                    options=[
                        io.DynamicCombo.Option("off", []),
                        io.DynamicCombo.Option("HLG", hdr),
                        io.DynamicCombo.Option("PQ", hdr),
                    ],
                ),
                io.Int.Input(
                    "chunk_frames",
                    default=24,
                    min=8,
                    max=512,
                    tooltip=(
                        "Decoded frames handed to RTX upscaling, interpolation, HDR and the encoder at a time. "
                        "Larger chunks use more RAM."
                    ),
                ),
                io.Boolean.Input(
                    "interpolate_first",
                    default=False,
                    tooltip=(
                        "Interpolate before RTX Video Super Resolution, so in-between frames are upscaled like the "
                        "rest and interpolation runs at the smaller size. SeedVR2 always runs first."
                    ),
                ),
                # Last, so graphs saved before it keep their widget values in place.
                io.String.Input(
                    "suffix",
                    default="",
                    optional=True,
                    tooltip=(
                        "The name the enhanced files get, for Enhance and Assemble. auto names it after these settings and "
                        "assembles the newest. Empty leaves it to the suffix inputs on those nodes."
                    ),
                ),
            ],
            outputs=[Options.Output(display_name="options")],
        )

    @classmethod
    def execute(
        cls,
        options,
        refine,
        latent_upscale,
        pixel_upscale,
        interpolation,
        trim_interpolation_pad,
        hdr,
        chunk_frames=24,
        interpolate_first=False,
        suffix="",
    ) -> io.NodeOutput:
        latent_on = latent_upscale["latent_upscale"] != "off"
        pixel = None
        if pixel_upscale["pixel_upscale"] == "SeedVR2":
            pixel = {
                "method": "seedvr2",
                **{
                    key: pixel_upscale[key]
                    for key in (
                        "dit",
                        "vae",
                        "scale",
                        "color_correction",
                        "seed",
                        "chunked",
                        "temporal_overlap",
                    )
                },
            }
        elif pixel_upscale["pixel_upscale"] == RTX_VSR_TARGET:
            pixel = {
                "method": "rtx_vsr",
                **{key: pixel_upscale[key] for key in ("width", "height", "quality")},
            }
        elif pixel_upscale["pixel_upscale"] != "off":
            pixel = {
                "method": "rtx_vsr",
                "scale": pixel_upscale["scale"],
                "quality": pixel_upscale["quality"],
            }
        method = {"off": None, "RIFE / FILM": "rife"}.get(interpolation["interpolation"], "rtx")
        values = {
            "refine": refine,
            "upscale": latent_on,
            "upscale_model": latent_upscale.get("model"),
            "scale": latent_upscale.get("scale", 1.0),
            "offload_upscaler": latent_upscale.get("offload", True),
            "pixel_upscale": pixel,
            "interpolate": method is not None,
            "interpolation_method": method or "rife",
            "interpolation_model": interpolation.get("model"),
            "multiplier": interpolation.get("multiplier", 2),
            "rtx_fg_mode": interpolation.get("mode", "MEDIUM"),
            "rtx_fg_shot_detection": interpolation.get("shot_change_detection", True),
            "trim_rife_padding": trim_interpolation_pad,
            "hdr": None
            if hdr["hdr"] == "off"
            else {
                "colorspace": hdr["hdr"],
                **{
                    key: hdr[key]
                    for key in ("contrast", "saturation", "middle_gray", "luminance", "debanding")
                },
            },
            "chunk_frames": chunk_frames,
            "interpolate_first": interpolate_first,
        }
        if (suffix or "").strip():
            values["enhancement_suffix"] = suffix.strip()
        return io.NodeOutput({**options, **values})


REFERENCE_SLOTS = 4


class MMH3LongTake(io.ComfyNode):
    """How shots continue: relay chains separate generations through each shot's last frame; one take samples
    the selected shots as the beats of one latent, one H3Forge context window per beat. A one take can also carry
    reference images, such as a location's set plates, which every window sees."""

    @classmethod
    def fingerprint_inputs(cls, window_per_beat=False, **kwargs):
        # The per-beat writer can depend on the run's saved beats. Reread the
        # manifest each queue; the writer caches replies by the resolved brief.
        return float("nan") if window_per_beat else False

    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="MMH3LongTake",
            display_name="MMH3 • Long take",
            category="MMH3/Cockpit",
            inputs=[
                Options.Input("options"),
                io.DynamicCombo.Input(
                    "continuity",
                    options=[
                        io.DynamicCombo.Option("relay", []),
                        io.DynamicCombo.Option(
                            "one take",
                            [
                                io.Float.Input(
                                    "overlap_seconds",
                                    default=2.0,
                                    min=0.5,
                                    max=10.0,
                                    step=0.1,
                                    tooltip=(
                                        "How long neighbouring windows share frames. Longer overlaps blend beats more "
                                        "gently and cost a little more."
                                    ),
                                ),
                                io.Float.Input(
                                    "max_window_seconds",
                                    default=33.0,
                                    min=5.0,
                                    max=60.0,
                                    step=0.5,
                                    tooltip=(
                                        "Longest window generation may use; 33 s lets two 30 s beats make a minute. A 30.7 s "
                                        "single pass at 768×1344 used about 73 GB."
                                    ),
                                ),
                                io.Float.Input(
                                    "refine_window_seconds",
                                    default=15.5,
                                    min=5.0,
                                    max=60.0,
                                    step=0.5,
                                    tooltip=(
                                        "Longest window refinement may use at the upscaled size; it adds windows as needed. "
                                        "Reference images cost memory: with two plates, refining ×1.35 on a 96 GB card needed "
                                        "about 9 s."
                                    ),
                                ),
                                io.Boolean.Input(
                                    "stagger",
                                    default=True,
                                    tooltip=(
                                        "Shift the windows a little every step so seams never sit in one place."
                                    ),
                                ),
                                io.Boolean.Input(
                                    "freenoise",
                                    default=True,
                                    tooltip=(
                                        "Start overlapping windows from shared noise so they agree where they meet."
                                    ),
                                ),
                            ],
                        ),
                    ],
                    tooltip="Bypassing this node is the same as relay.",
                ),
                # After continuity, so the values of graphs saved before it keep their places.
                io.Int.Input(
                    "shot_count",
                    default=3,
                    min=1,
                    max=999,
                    tooltip=(
                        "How many shots to make from first_shot, or in a one take how many beats make the take. One "
                        "prompt box each. Bypassing this node leaves it unset: every box from first_shot to the last "
                        "one with text is made."
                    ),
                ),
                *[
                    io.Image.Input(
                        f"reference_{n}",
                        optional=True,
                        tooltip=(
                            f"One take only, kept for older graphs: a reference image every window sees, <Picture {n}> in the "
                            "Shot prompts. MMH3 • References holds pictures, RefPack sets "
                            "and RefMods, and works in relay too; its pictures win over these."
                        ),
                    )
                    for n in range(1, REFERENCE_SLOTS + 1)
                ],
                io.Int.Input(
                    "frozen_steps",
                    default=-1,
                    min=-1,
                    max=999,
                    tooltip=(
                        "One take only. Frozen hand-over: the first this many steps run once for the whole take, then "
                        "the draft is read where each window hands over, and only where it changes abruptly is the "
                        "later window redone against the earlier window's picture. The rest runs once. Without it "
                        "the later window can cut hard where it takes over. -1 is automatic (about half the steps: "
                        "16 of 30, 3 of 6), 0 is off; 8 of 30 is too few. Costs the frozen steps again for each "
                        "hand-over redone, nothing extra when every hand-over reads smooth."
                    ),
                ),
                # Last so the one-take and relay widget positions in existing graphs stay put.
                io.Boolean.Input(
                    "window_per_beat",
                    display_name="window per beat",
                    default=False,
                    optional=True,
                    tooltip=(
                        "One take only. Size each window to its beat and shared overlap. "
                        "The H3 limit is 362 frames per window."
                    ),
                ),
            ],
            outputs=[
                Options.Output(display_name="options"),
                io.Int.Output(
                    display_name="shot_count", tooltip="The shot_count set here, to wire elsewhere."
                ),
                io.Combo.Output(
                    display_name="continuity",
                    options=["relay", "one take"],
                    tooltip=(
                        "The continuity set here, for the prompt writer, which takes the same two values."
                    ),
                ),
            ],
        )

    @classmethod
    def execute(
        cls, options, continuity, shot_count=3, frozen_steps=-1, window_per_beat=False, **references
    ) -> io.NodeOutput:
        options = {
            key: value for key, value in options.items() if key not in ("take", "take_references")
        }
        options["shot_count"] = shot_count
        if continuity["continuity"] == "relay":
            return io.NodeOutput(options, shot_count, "relay")
        slots = [references.get(f"reference_{n}") for n in range(1, REFERENCE_SLOTS + 1)]
        images = [image for image in slots if image is not None]
        if any(image is None for image in slots[: len(images)]):
            raise ValueError(
                "Connect reference images from reference_1 on without gaps; they are <Picture 1>, "
                "<Picture 2> and so on in that order."
            )
        take = {
            key: continuity[key]
            for key in (
                "overlap_seconds",
                "max_window_seconds",
                "refine_window_seconds",
                "stagger",
                "freenoise",
            )
        }
        take["frozen_steps"] = frozen_steps
        if window_per_beat:
            take["window_per_beat"] = True
        # The images ride beside the settings, which are saved in the manifest.
        return io.NodeOutput(
            {**options, "take": take, **({"take_references": images} if images else {})},
            shot_count,
            "one take",
        )


class MMH3Notify:
    """Tells you a queue finished: a browser notification and chime (frontend), and optionally an ntfy push."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "trigger": (ANY,),
                "browser_notification": ("BOOLEAN", {"default": True}),
                "sound": ("BOOLEAN", {"default": True}),
                "ntfy_topic": (
                    "STRING",
                    {"default": "", "tooltip": "Leave empty for no phone push."},
                ),
                "ntfy_server": ("STRING", {"default": "https://ntfy.sh"}),
            }
        }

    RETURN_TYPES = ()
    FUNCTION = "notify"
    CATEGORY = "MMH3/Cockpit"
    OUTPUT_NODE = True

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def notify(self, trigger, browser_notification, sound, ntfy_topic, ntfy_server):
        message = (
            f"MMH3 run {trigger} finished." if isinstance(trigger, str) else "MMH3 queue finished."
        )
        sent = ""
        if ntfy_topic.strip():
            request = urllib.request.Request(
                f"{ntfy_server.rstrip('/')}/{ntfy_topic.strip()}",
                data=message.encode(),
                method="POST",
                headers={"Title": "ComfyUI", "Tags": "clapper"},
            )
            try:
                urllib.request.urlopen(request, timeout=10).close()
                sent = " Push sent."
            except OSError as error:
                sent = f" Push failed: {error}"
        return {
            "ui": {
                "text": [message + sent],
                "mmh3_notify": [
                    {"message": message, "browser": browser_notification, "sound": sound}
                ],
            }
        }
