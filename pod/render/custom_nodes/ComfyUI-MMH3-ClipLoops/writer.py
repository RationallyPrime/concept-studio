"""MMH3 • Shot prompt writer: a local Qwen model turns a scene into the cockpit's shot prompts, one per shot box.

Models are folders under models/LLM, where ComfyUI-QwenVL-Mod keeps its downloads (models/LLM/Qwen-VL/<repo>), so
models already fetched with that pack are reused. The checkpoint's format picks the runtime: bf16 loads here through
Transformers, and FP8 and NVFP4 run on vLLM (vllm_server.py). The model list offers Lilith-31B only."""

import gc
import hashlib
import importlib.util
import json
import logging
import math
import re
import shutil
import time
from fnmatch import fnmatch
from pathlib import Path
from typing import Any

import comfy.model_management as mm
import folder_paths
import numpy as np
import torch
from PIL import Image
from server import PromptServer

from . import openrouter, telemetry, vllm_server
from .cockpit import compose_prompt, format_prompt_file

MAX_SHOTS = 8
AUTO = "auto"
LOCAL = "local (Lilith on vLLM)"
HOSTED = "OpenRouter"
BACKENDS = [HOSTED, LOCAL]  # Grok 4.7 first (2026-12-02), the local model is the fallback
QUANTIZATION = ["none (bf16)", "8-bit", "4-bit"]
# The writer's only model (2026-12-01): Lilith-31B, a Gemma 4 31B finetune, quantized to NVFP4A16 (FP4 weights,
# bf16 activations, data-free, vision tower kept) with llm-compressor 0.14. There is no public build of it; this repo is
# ours. Listed whether or not it is here, and fetched on first use. Anything else goes through download_repo.
LILITH_REPO = "RationallyPrime/Lilith-31B-v1.0-NVFP4A16"
CATALOGUE = {
    LILITH_REPO: (
        20,
        "darthcrawl's Lilith-31B-v1.0 (Gemma 4 31B, heretic base, roleplay and creative-writing finetune), "
        "NVFP4A16 built by us. Runs on vLLM with CUDA graphs and an FP8 cache.",
    ),
}
SKIPPED_FILES = [
    "*.md",
    ".git*",
    "*.gguf",
    "*.bin",
    "*.pt",
    "*.pth",
    "*.py",
    "*.sh",
    "*.png",
    "*.jpg",
    "*.webp",
]
DISK_MARGIN = 20e9  # the pod kit's own reserve
SECTION = re.compile(
    r"^[ \t#*]*===[ \t]*(reference_sections(?:[ \t]+\d+)?|opening|soundscape|music|(?:shot|aspect)[ \t]+(\d+))[^\n=]*===[ \t*]*$",
    re.IGNORECASE | re.MULTILINE,
)
FENCE = re.compile(r"^[ \t]*```\w*[ \t]*$", re.MULTILINE)
LOADED = {}
# Replies already written, by everything that shapes them (see reply_key). ComfyUI reruns the writer whenever anything
# upstream changes, the run name or a LoRA included, and a new reply would mean new prompts; with this the same brief,
# cast, settings and text_seed give back the same draft. A new draft takes a new text_seed.
WRITTEN = {}
WRITTEN_MAX = 64

# The h3-prompt-writing skill, verbatim, but only the parts this run can use (2026-12-02: the whole skill was
# about 19k tokens, read again on every run). SKILL.md and the base guide always; the full-reference guide only when
# the shots are Ref2VA texts; from the pipe-timeline guide only its long-take hand-off section, and only for a one
# take: the rest of it is about pipes, durations and node settings, which the cockpit handles. The parts every run
# shares come first, so a kept server's prefix cache can reuse them.
SKILL_DIR = Path(__file__).parent / "skills" / "h3-prompt-writing"
SKILL_FILES = [
    "SKILL.md",
    "references/base-en.txt",
    "references/ref-en.txt",
    "references/pipe-timeline-en.txt",
]
HANDOFF_SECTION = (
    "## 6a. ",
    "## 7. ",
)  # pipe-timeline-en.txt: from the first heading up to the second


def skill_file(name):
    return (SKILL_DIR / name).read_text(encoding="utf-8").strip()


def handoff_section():
    text = skill_file("references/pipe-timeline-en.txt")
    start = text.index(HANDOFF_SECTION[0])
    return text[start : text.index(HANDOFF_SECTION[1], start)].strip()


def skill_text(continuity, ref2va):
    """The system prompt's opening: the skill files this run needs, each whole, and what was left out."""
    parts = [
        ("SKILL.md", skill_file("SKILL.md")),
        ("references/base-en.txt", skill_file("references/base-en.txt")),
    ]
    if ref2va:
        parts.append(("references/ref-en.txt", skill_file("references/ref-en.txt")))
    if continuity == "one take":
        parts.append(("references/pipe-timeline-en.txt, section 6a", handoff_section()))
    return (
        "You write prompts for MiniMax H3, a model that makes video with sound from text. Below is the "
        "h3-prompt-writing skill: SKILL.md and the parts of its reference guides this job needs. Follow it for "
        "everything about how an H3 prompt is written. Where SKILL.md points to a guide or a section that is not "
        "below, this job does not need it. After the skill comes this node's task.\n\n"
        + "\n\n".join(f'<skill_file path="{name}">\n{text}\n</skill_file>' for name, text in parts)
    )


# H3 Image mode (2026-12-02): the same node writes still-image prompts with MiniMax's h3-image-prompt-writing skill,
# verbatim minus its rendering parts (scripts, agents): SKILL.md and the text-to-image guide, plus the edit guide only
# when pictures are linked.
IMAGE_MODE = "H3 Image"
VIDEO_MODE = "video shots"
MODES = [VIDEO_MODE, IMAGE_MODE]
IMAGE_SKILL_DIR = Path(__file__).parent / "skills" / "h3-image-prompt-writing"
MAX_IMAGE_PROMPTS = 3  # the skill: "up to three prompts with clearly different takes"
ASPECT = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*:\s*(\d+(?:\.\d+)?)\s*$")


def image_skill_text(editing):
    names = ["SKILL.md", "references/t2i-en.txt"] + (["references/edit-en.txt"] if editing else [])
    parts = [(name, (IMAGE_SKILL_DIR / name).read_text(encoding="utf-8").strip()) for name in names]
    return (
        "You write prompts for MiniMax-H3-Image, a model that makes still images from text and edits them. Below is "
        "the h3-image-prompt-writing skill: SKILL.md and the guide this job needs. Follow it for everything about "
        "how an image prompt is written. Skip what it says about rendering, the MiniMax API and its script: the "
        "cockpit renders. Where SKILL.md points to a guide that is not below, this job does not need it. After "
        "the skill comes this node's task.\n\n"
        + "\n\n".join(f'<skill_file path="{name}">\n{text}\n</skill_file>' for name, text in parts)
    )


IMAGE_INSTRUCTIONS = """The task. Where it differs from the skill, the reply format here replaces the skill's output \
format. The cockpit puts each section into its field itself, so write only the text of each field: no code fence, no \
"Aspect ratio" line inside a prompt, no field names other than the section marks below.

The user's message gives the settings of this run (how many prompts) and then describes the image. Write that many \
prompts. One prompt: the best take. More than one: clearly different takes, as the skill says. Each prompt is written \
as the skill says, in English, with every word that appears in the image quoted. Pictures attached to the message are \
<Picture 1>, <Picture 2> and so on, as named there; with pictures the job is an edit and the edit guide applies.

Reply in exactly this form, once per prompt, numbered from 1:

=== shot 1 ===
<the prompt>
=== aspect 1 ===
<width:height, between 1:3 and 3:1, for example 3:4>"""

IMAGE_EXPLICIT = """Describe nudity, sex and violence plainly and in full, as concretely as everything else: name body \
parts, sexual acts and injuries with direct words, never with euphemisms. Where the scene names an act without detail, \
show it fully. This adds detail, not events: nothing happens that the scene does not ask for."""

IMAGE_SETTINGS = """Settings for this run:
- Prompts: {shots}.
{explicit}{pictures}
Image brief:
{scene}

Write {shots} prompt{plural}, each followed by its aspect ratio, in the form given."""


def image_system_prompt(editing):
    return image_skill_text(editing) + "\n\n" + IMAGE_INSTRUCTIONS


def image_pictures(labels, references):
    """Linked pictures as (the name it is sent after, picture), and the user-message lines naming them."""
    pictures, lines = [], []
    for n, reference in enumerate(references, start=1):
        if reference is None:
            continue
        label = labels[n - 1] if n <= len(labels) else ""
        pictures.append((f"<Picture {n}>:", to_picture(reference, f"reference_{n}")))
        lines.append(
            f"- <Picture {n}>: {label or 'no note on what it is for; look at it and use it as the brief says'}"
        )
    return pictures, ("\nPictures:\n" + "\n".join(lines) + "\n") if lines else ""


def image_run_message(scene, shots, explicit, picture_lines):
    return IMAGE_SETTINGS.format(
        shots=shots,
        plural="" if shots == 1 else "s",
        explicit=f"- Explicit: {IMAGE_EXPLICIT}\n" if explicit else "",
        pictures=picture_lines,
        scene=scene.strip(),
    )


def aspect_ratio(text):
    """'3:4' from the model's aspect section: width:height between 1:3 and 3:1, or ValueError."""
    match = ASPECT.match(text.splitlines()[0] if text.strip() else "")
    if not match:
        raise ValueError(f"The model's aspect ratio is not width:height: {text[:80]!r}.")
    width, height = float(match[1]), float(match[2])
    if not height or not 1 / 3 - 1e-9 <= width / height <= 3 + 1e-9:
        raise ValueError(f"The model chose {match[1]}:{match[2]}, outside 1:3 to 3:1.")
    return f"{match[1]}:{match[2]}"


def parse_image(reply, shots):
    sections = parse(reply, shots)
    for n in range(1, shots + 1):
        sections[f"aspect {n}"] = aspect_ratio(sections.get(f"aspect {n}", ""))
    return sections


# Nothing in the system prompt changes from run to run: it depends only on the continuity and on whether the shots are
# Ref2VA texts, so a kept server reads it once and its prefix cache serves every later run. The run's own numbers and
# switches, the pictures and the scene all go in the user message (run_message).
INSTRUCTIONS = """The task. Where it differs from the skill, the task wins: the shot lengths, the continuity rules and \
the reply format here replace the skill's. The cockpit puts each section into its field itself, so write only the text \
of each field: no field names, and no picture-alignment line.

The user's message opens with the settings of this run (how many shots, how long each is, how many words each gets, \
the dialogue rule and any others), says what each attached picture is, and then describes a scene. Split the scene \
into that many shots and write the description of each shot, in story order. The settings are part of this task.

{continuity}

Every shot's description is read on its own: the video model sees one shot's text and nothing else. A name alone \
tells it nothing. So first write the opening, once for the whole scene. The cockpit puts it, exactly as written, at the \
start of every shot, so every shot opens with the same text:
- The visual style in a few words (for example "Live-action, cinematic,").
- Then each person who is on screen in every shot, in full: face, hair, build and clothing, and their label or alias \
beside them when they have one.
- Only what holds for the whole scene: no positions, actions, expressions or camera, and no words such as "still", \
"again" or "now".

Then write each shot from these parts, in this order, without repeating the opening:
1. In every shot after the first: the closing sentence of the shot before, word for word (part 3 of that shot).
2. What happens, in time order: movements, gestures, expressions, the camera, and sounds as they happen. Someone who is \
on screen in only some shots is described in full in each of those shots, in the same words every time; mention a \
person only in shots where they are on screen.
3. In every shot except the last: one closing sentence saying where each person is in the frame and what they are doing \
at that moment, for example "She is in the lower left foreground, rising from a crouch and turning toward frame right."

In every shot the description also:
- Writes camera movement as part of a sentence: push in, pull out, pan, truck, tilt, arc, tracking or static, adding \
"with small amplitude" or "at slow speed" when it matters.
- Writes every spoken line in this one form, with the speaker's ID in brackets right before "says": The tall man with a \
low, rough voice (S1) says: <d>[English] Not tonight.</d> The ID, (S1), (S2) and so on, belongs to one person for the \
whole scene and is written at every line, never left out. Someone who never speaks gets no ID. The words inside <d> are exactly as given.
- Follows the dialogue rule in the settings.
- Keeps every detail the user gives and changes nothing about what happens: no softening, no censoring, no added events, \
and no fades, titles or endings the user did not ask for.
- Is in English, except spoken words, lyrics and visible text, which stay in their own language.
- Has about the number of words the settings give.

{references}{refmods}Then write, once for the whole scene, the sound every shot shares. Every shot gets these two texts unchanged, so describe \
a steady bed with nothing tied to a moment in the story: no swells, entrances, endings or changes at particular points.
- soundscape: one to three sentences about the ambient sound, action sounds and breathing. No speech.
- music: one or two sentences about background music only the audience hears (instruments, tempo, texture), or N/A for \
none.

Reply with exactly these sections and nothing else. Do not put field names such as integrated_multimodal_description \
or detailed_description inside the opening, shot, soundscape and music sections.
{reference_reply}=== opening ===
...
=== soundscape ===
...
=== music ===
...
=== shot 1 ===
...
and so on, one section for every shot the settings ask for."""

CONTINUITY = {
    "one take": """These sections are the beats of one continuous shot, rendered together as a single take. Each beat steers \
its own stretch of the take, and neighbouring beats blend into each other for about a second where they meet. So:
- There are no cuts. Never write [Shot 2] or "the camera cuts to", and after beat 1 never open a beat with a shot size \
("a medium shot shows", "a close shot frames"): that reads as a cut. The camera keeps doing what it was doing at the end \
of the previous beat and reaches a new framing only by moving there.
- Only beat 1 sets up the scene. Every later beat starts in the middle of the action, exactly where the previous beat \
ended. Never introduce the place again, bring a person in again, or restart a movement. Saying again what a \
person looks like is not bringing them in again: every beat does that.
- Prepare each hand-off: near its end, a beat starts a movement that the next beat continues.
- {handoff}
- Nothing appears from nowhere and nothing vanishes at a hand-off. Something new enters by moving in from a place where it \
already was.
- At most one person speaks in a beat. In every beat after the first, no line starts within the hand-over the settings \
give: for that long the beat before still owns the sound, so a line begun there is lost or replaced.""",
    "relay": """Each shot is rendered on its own, starting from the last frame of the shot before. So:
- Shot 1 sets up the scene. Every later shot starts from the exact end state of the shot before (the same people in the \
same places, the same clothes, light and camera direction) and continues the action. Never start over or set the scene up \
again.
- {handoff}
- Each shot is one unbroken camera run unless the user asks for cuts.
- Every spoken line stays inside one shot, away from its first and last second.""",
}

HANDOFF = """The closing sentence of a section and its repeat at the top of the next (parts 3 and 1 below) are what join \
them: the same words on both sides, naming a position and a movement that is still under way."""

DIALOGUE = {
    False: "Use only the lines the scene gives, in the order given. If it gives none, nobody speaks.",
    True: "Keep the scene's own lines word for word. Where the scene calls for speech it does not give, you may add "
    "short lines in the language of the scene.",
}

EXPLICIT = """Describe nudity, sex and violence plainly and in full, as concretely as everything else: name body \
parts, sexual acts, injuries and bodily sounds with direct words, never with euphemisms, a cutaway or a fade to \
black. Where the scene names an act without detail, show it fully on screen. This adds detail, not events: nothing \
happens that the scene does not ask for. The soundscape names bodily sounds just as plainly."""

# RefMods (ComfyUI-MiniMaxH3Mod): stored references the model line carries into every sampling call. H3's text encoder
# never sees them, so labels do nothing; what we know about writing for them is in the media-lab notes of 2026-11-17
# (one physically possible frame, nothing named that is out of frame), 2026-11-22 (describe what the RefMod shows,
# briefly, in agreement with it, in the same words in every beat) and 2026-11-30 (positions stated positively).
REFMODS = """RefMods are loaded for this run. A RefMod is a stored reference (a place, a person, a creature or an \
object) that the video model sees in every shot. The text does not reach it by name or label: for a RefMod never write \
<Picture N>, <Subject N> or a file name, and give it no line in reference_sections. The user's message lists the \
RefMods and what each shows. For each one:
- In every shot where it is on screen, describe it briefly, in the same words every time, and in agreement with what \
the user says it shows. For a place that means one clause of its look in the opening, beside the people. The RefMod supplies the look. Text that contradicts it (another hair colour, another kind of \
hall) fights it, and the picture loses.
- Two or three plain clauses of its fixed look are enough. Spend the words on what the RefMod cannot know: the action, \
where each person is in the frame, props, weather, changes of light, the camera and the sound.
- For a place, describe one view that can exist in a single frame and name nothing that is out of that frame: whatever \
the text names gets put in the picture.
- Say where things are, never what they do not do: "she stays at the foot of the steps", not "she does not climb".
- Where the user has not said what a RefMod shows, invent nothing about its look: no colours, materials or \
architecture beyond what the scene itself says. A plain noun from the scene ("the audience hall") is enough, and the \
RefMod fills in the rest.

"""

REFMOD_LINES = """RefMods loaded for this run (the video model sees them; the text has no label for them):
{lines}"""

SETTINGS = """Settings for this run:
- Shots: {shots}{duration} ({continuity}).
- Words: about {words} in each shot.
- Dialogue: {dialogue}
{overlap}{explicit}{pictures}
Scene:
{scene}

Write {shots} shots ({continuity}). Check each one before you finish: it repeats the closing sentence of the shot \
before, it does not repeat the opening, and every spoken line has its (S1) or (S2)."""


def system_prompt(continuity, ref2va, refmods=False, reference_table=False):
    """Everything the model is told that does not change between runs of one kind."""
    return (
        skill_text(continuity, ref2va)
        + "\n\n"
        + INSTRUCTIONS.format(
            continuity=CONTINUITY[continuity].format(handoff=HANDOFF),
            references=REFERENCE_RULES if reference_table else REF2VA if ref2va else "",
            refmods=REFMODS if refmods else "",
            reference_reply=reference_reply(continuity, reference_table) if ref2va else "",
        )
    )


# The Long take's overlap_seconds default (cockpit.MMH3LongTake). Under handoff=lead the earlier window owns the sound for
# this long at the start of each later beat (H3Forge context.py, _audio_lead_spans).
DEFAULT_OVERLAP = 2.0


def run_message(
    scene,
    shots,
    seconds,
    continuity,
    write_dialogue,
    explicit,
    picture_lines,
    refmods="",
    overlap: float | list[float] = DEFAULT_OVERLAP,
    beat_seconds=(),
):
    """What changes with every run: the settings, what each picture and RefMod is, and the scene."""
    picture_lines = "\n\n".join(part for part in (picture_lines, refmods) if part)
    hand_over = ""
    if continuity == "one take":
        if not isinstance(overlap, list):
            hand_over = (
                f"- Hand-over: the first {overlap:g} seconds of every beat after the first still sound as the beat "
                "before.\n"
            )
        else:
            durations = ", ".join(f"{n}: {length:g} s" for n, length in enumerate(beat_seconds, 1))
            zones = ", ".join(f"{n}: {length:g} s" for n, length in enumerate(overlap, 2))
            hand_over = f"- Beat lengths: {durations}.\n"
            if zones:
                hand_over += f"- Hand-over: no spoken line starts before these local times in each beat: {zones}.\n"
    return SETTINGS.format(
        shots=shots,
        duration="" if isinstance(overlap, list) else f", of about {seconds:g} seconds each",
        continuity=continuity,
        words=max(60, min(300, round(seconds * 12))),
        dialogue=DIALOGUE[write_dialogue],
        overlap=hand_over,
        explicit=f"- Explicit: {EXPLICIT}\n" if explicit else "",
        pictures=f"\n{picture_lines}\n" if picture_lines else "",
        scene=scene.strip(),
    )


LONG_TAKE = "MMH3LongTake"
REFMOD_LOADER = "MiniMaxH3RefModsLoader"
REFMOD_BRIDGE = "MiniMaxH3RefModContinuumBridge"
NO_REFMOD = "(none)"  # MiniMaxH3RefModsLoader.NONE


def nodes_of(prompt, class_type):
    return [
        node.get("inputs", {})
        for node in (prompt or {}).values()
        if node.get("class_type") == class_type
    ]


def refmods_in_graph(prompt):
    """The names of the RefMods this graph loads, in loader order. None when every bridge is switched off. A bypassed
    node is not in the prompt at all."""
    bridges = nodes_of(prompt, REFMOD_BRIDGE)
    if bridges and not any(bridge.get("enable", True) is not False for bridge in bridges):
        return []
    names = []
    for inputs in nodes_of(prompt, REFMOD_LOADER):
        for key in sorted(
            (key for key in inputs if key.startswith("mod_")), key=lambda key: int(key[4:])
        ):
            name, strength = inputs[key], inputs.get(f"strength_{key[4:]}", 1.0)
            if (
                isinstance(name, str)
                and name
                and name != NO_REFMOD
                and strength != 0
                and name not in names
            ):
                names.append(name)
    return names


def refmod_lines(names, notes):
    """The user-message lines: the user's notes on what the loaded RefMods show. File names stay out: given one, the
    model wrote it into a shot ("The owner's workshop v1 shows", test of 2026-12-02)."""
    if notes:
        lines = [f"- {note}" for note in notes]
    elif names:
        lines = [
            f"- {len(names)} loaded, and nobody has said what {'it shows' if len(names) == 1 else 'they show'}."
        ]
    else:
        return ""
    return REFMOD_LINES.format(lines="\n".join(lines))


def graph_view(graph_context, prompt, continuity=AUTO):
    """What the writer needs to know about the rest of the graph: {'continuity', 'take_references', 'refmods'}.

    The cockpit's frontend fills graph_context at every queue (mmh3_cockpit.js, writerContext), which makes the Long
    take's mode and the loaded RefMods real inputs of this node: ComfyUI's cache key follows a node's inputs, and its
    IS_CHANGED pass gets no graph (PR 95 review), so reading the hidden prompt alone could reuse a stale result. A graph
    queued through the API carries no graph_context; then the hidden prompt is read, and such a graph should set
    continuity itself."""
    try:
        view = json.loads(graph_context) if graph_context else None
    except ValueError:
        view = None
    if isinstance(view, dict) and view.get("ambiguous"):
        # Several Long take nodes that disagree: an explicit continuity decides, and the writer's own sockets decide Ref2VA.
        if continuity == AUTO:
            raise ValueError(
                "This graph has Long take nodes that disagree (one take and relay, or with and without "
                "references). Set continuity on the writer."
            )
        return {
            "continuity": continuity,
            "take_references": None,
            "refmods": [name for name in view.get("refmods") or [] if isinstance(name, str)],
        }
    if isinstance(view, dict) and view.get("continuity") in CONTINUITY:
        overlap = seconds_or_none(view.get("overlap"))
        return {
            "continuity": view["continuity"],
            "take_references": view.get("take_references"),
            "refmods": [name for name in view.get("refmods") or [] if isinstance(name, str)],
            **({"overlap": overlap} if overlap is not None else {}),
            **(
                {"beat_timing": view["beat_timing"]}
                if isinstance(view.get("beat_timing"), dict)
                else {}
            ),
        }
    # An explicit continuity is never inferred: reading it can fail (a linked or split Long take), and the error's own
    # advice is to set it on the writer.
    return {
        "continuity": continuity_in_graph(prompt) if continuity == AUTO else continuity,
        "take_references": long_take_has_references(prompt),
        "refmods": refmods_in_graph(prompt),
    }


def seconds_or_none(value):
    return float(value) if isinstance(value, int | float) and not isinstance(value, bool) else None


def run_overlap(options, view, prompt):
    """The overlap the take will use: the Long take's resolved setting on the options wire, then the frontend's graph
    context (which also keys ComfyUI's cache), then the hidden prompt, then the node default."""
    take = (options or {}).get("take")
    resolved = seconds_or_none(take.get("overlap_seconds")) if isinstance(take, dict) else None
    if resolved is not None:
        return resolved
    from_view = seconds_or_none((view or {}).get("overlap"))
    return from_view if from_view is not None else overlap_in_graph(prompt)


TAKE_DEFAULTS = {"max_window_seconds": 33.0, "stagger": True, "freenoise": True}


def latent_frame(latent):
    """The first decoded frame of a video latent on H3's grid (FRAME_PER_TOKEN 1, 4, 4, 4, 4)."""
    return latent // 5 * 17 + (0, 1, 5, 9, 13)[latent % 5]


def hand_over_reach(plan, max_phase):
    """Seconds into each later beat that the window before still covers, at most. Under handoff=lead that window
    owns the sound there. Windows round up to the latent cadence, and a staggered inner window starts up to
    max_phase latents later than planned (H3 Forge context.window_starts), so its end moves as far."""
    reach = 0.0
    for index, start in enumerate(plan["starts"][:-1]):
        end = start + plan["window"] + (max_phase if index else 0)
        reach = max(reach, (latent_frame(end) - plan["frame_cuts"][index + 1]) / 24)
    return reach


def hand_over_seconds(shots, seconds, take):
    """The writer's no-line zone at the start of every later beat: the take's planned hand-over, rounded up to a
    tenth of a second and never under the overlap setting. Falls back to the setting when the take can't be planned
    here (no H3 Forge, or windows past the maximum), which Generate then refuses anyway."""
    overlap = seconds_or_none(take.get("overlap_seconds")) or DEFAULT_OVERLAP
    if shots < 2:
        return overlap
    try:
        from . import takes

        frames = max(5, round(shots * seconds * 24))
        while frames % 17 != 5:
            frames += 1
        settings = {**TAKE_DEFAULTS, **take, "overlap_seconds": overlap}
        plan = takes.plan_take(frames, [seconds] * shots, settings)
        phase = (
            takes.forge_module("context").max_stagger_phase(plan["window"], plan["overlap"])
            if plan["stagger"]
            else 0
        )
    except Exception:
        return overlap
    return max(overlap, math.ceil(hand_over_reach(plan, phase) * 10) / 10)


def writer_timing(shots, seconds, continuity, options, view, prompt):
    """Resolve the same beat overrides and layout Generate uses for an opt-in one take."""
    overlap = run_overlap(options, view, prompt)
    take = (options or {}).get("take")
    graph = view.get("beat_timing")
    graph_takes = nodes_of(prompt, LONG_TAKE)
    api_take = graph_takes[0] if len(graph_takes) == 1 else {}
    if continuity != "one take" or not (
        take.get("window_per_beat")
        if take is not None
        else graph is not None or api_take.get("window_per_beat") is True
    ):
        return (
            hand_over_seconds(shots, seconds, {**(take or {}), "overlap_seconds": overlap}),
            (),
            None,
        )

    from . import takes
    from .cockpit import MMH3ShotPrompts, seconds_to_frames
    from .runs import folder_name, read_manifest, run_base, run_path, take_start

    dynamic = api_take.get("continuity")
    api_settings = (
        dynamic
        if isinstance(dynamic, dict)
        else {key: api_take.get(f"continuity.{key}") for key in TAKE_DEFAULTS}
    )
    selected = take if take is not None else graph or api_settings
    settings = {
        **TAKE_DEFAULTS,
        **{key: selected[key] for key in TAKE_DEFAULTS if selected.get(key) is not None},
        "window_per_beat": True,
        "overlap_seconds": overlap,
    }
    graph = graph or {}
    overrides = graph.get("seconds")
    first = graph.get("first_shot")
    if not isinstance(overrides, list):
        shot_prompts = nodes_of(prompt, "MMH3ShotPrompts")
        overrides = []
        if len(shot_prompts) == 1:
            inputs = shot_prompts[0]
            raw, first = inputs.get("shots_json"), inputs.get("first_shot")
            entries = MMH3ShotPrompts.entries(raw) if isinstance(raw, str) else []
            overrides = [float((entry or {}).get("seconds") or 0) for entry in entries]
    runs = nodes_of(prompt, "MMH3Run")
    run_inputs = runs[0] if len(runs) == 1 else {}
    draft = (options or {}).get("draft", graph.get("draft", run_inputs.get("draft", False)))
    action = graph.get("action") or next(
        (node["action"] for node in nodes_of(prompt, "MMH3GenerateTakes") if "action" in node),
        "generate",
    )
    explicit_first = first if isinstance(first, int) else 1
    manifest = {"clips": {}}
    if not explicit_first or action == "reroll last":
        run = graph.get("run")
        if options and options.get("run_base"):
            run = folder_name(options["run_base"], options.get("run_number", 0), draft)
        elif not run and isinstance(run_inputs.get("run_name"), str):
            base = run_base(
                run_inputs["run_name"],
                *(run_inputs.get(key, "") for key in ("project", "scene", "shot")),
            )
            run = folder_name(base, run_inputs.get("run_number", 0), draft)
        if run:
            manifest = read_manifest(run_path(run))
    first, saved = take_start(manifest, explicit_first, action)
    if saved is not None:
        shots = saved["take"]["covers"][1] - first + 1
    else:
        count = (options or {}).get(
            "shot_count", graph.get("shot_count", api_take.get("shot_count"))
        )
        if isinstance(count, int):
            shots = count
    if not 1 <= shots <= MAX_SHOTS:
        raise ValueError(
            f"The shot prompt writer supports 1 to {MAX_SHOTS} beats. "
            f"Enter prompts in the beat boxes to generate this {shots}-beat take."
        )
    overrides = [seconds_or_none(value) for value in overrides[first - 1 : first - 1 + shots]]
    overrides.extend([None] * (shots - len(overrides)))
    frames, lengths = takes.take_timing(
        overrides, (options or {}).get("frames_per_shot") or seconds_to_frames(seconds), draft
    )
    plan = takes.plan_take(frames, lengths, settings)
    layouts = takes.window_layouts(plan)
    # The lead path assigns the overlap's final audio tick to the earlier beat.
    # Round each beat up to the next tenth so a line cleared by the writer fits.
    zones = []
    for index, cut in enumerate(plan["frame_cuts"][1:-1]):
        end = max(
            layout[index]["start_frame"] + layout[index]["length_frames"] for layout in layouts
        )
        hand_over_end = math.ceil(end * 5 / 3) / 40
        reach = max(0, hand_over_end - cut / takes.FPS)
        zones.append(math.ceil(reach * 10 - 1e-9) / 10)
    return zones, lengths, first


def overlap_in_graph(prompt):
    """The Long take's overlap in seconds, the longest if several set one; the node default when none is readable."""
    found = []
    for inputs in nodes_of(prompt, LONG_TAKE):
        value = inputs.get("continuity")
        seconds = (
            value.get("overlap_seconds")
            if isinstance(value, dict)
            else inputs.get("continuity.overlap_seconds")
        )
        if isinstance(seconds, int | float) and not isinstance(seconds, bool):
            found.append(float(seconds))
    return max(found, default=DEFAULT_OVERLAP)


def long_take_has_references(prompt):
    """Whether the graph's Long take node hands reference images to H3. None when the graph has no Long take."""
    takes = nodes_of(prompt, LONG_TAKE)
    if not takes:
        return None
    return any(
        key.startswith("reference_") and value is not None
        for inputs in takes
        for key, value in inputs.items()
    )


def continuity_in_graph(prompt):
    """What the graph's Long take node is set to. Bypassed or absent, the cockpit relays (cockpit.MMH3LongTake)."""
    found = set()
    for node in (prompt or {}).values():
        if node.get("class_type") != LONG_TAKE:
            continue
        value = node.get("inputs", {}).get("continuity")
        if isinstance(value, dict):
            value = value.get("continuity")
        if not isinstance(value, str) or value not in CONTINUITY:
            raise ValueError(
                "The Long take node's continuity is linked from elsewhere, so the writer can't read it. "
                "Set continuity on the writer."
            )
        found.add(value)
    if len(found) > 1:
        raise ValueError(
            "This graph has Long take nodes set to both one take and relay. Set continuity on the writer."
        )
    return found.pop() if found else "relay"


PICTURES = """Pictures are attached above, each sent after its name. Write from what they actually show, not from \
what the scene's words might suggest: where a picture and the scene's words disagree about how something looks, the \
picture wins; where they disagree about what happens, the words win.
{lines}"""

START_FRAME = """- The start frame is the first frame of shot 1. Shot 1 starts from it: describe its people, clothing, place, \
light and composition as they are in the picture."""

END_FRAME = """- The end frame is the last frame of shot {shots}. Steer shot {shots} so it ends on exactly that frame: the \
same people in the same places, with the same clothing, light, composition and camera direction."""

# Relay: H3 gets no reference images, so the pictures only shape the prose.
REFERENCE = """- <Picture {n}> is a reference for "{label}". Wherever "{label}" is on screen, describe what the picture shows \
(for a person: face, hair, build and clothing; for a creature or object: size, shape, colour and surface; for a place: \
architecture, materials, props and light): in the opening when it is on screen in every shot, otherwise in the same \
words in each shot where it is. Take only the look from it, not its pose \
or framing. Never write <Picture {n}> or any other label in a shot."""

# One take: the Long take node sends the same images to H3 as <Picture 1>-<Picture 4>, so the beats are Ref2VA texts.
REF2VA = """The user attaches reference pictures named <Picture 1> and so on and says what each shows. H3 receives \
the same pictures as numbered reference images with the same numbers, so the shots are Ref2VA texts written as the \
skill's full-reference guide (ref-en.txt) says.
- Write reference_sections once for the whole take: exactly three fields, each starting on its own line with its name and \
a colon: subject_definitions, summary and retention_analysis. subject_definitions gives every referenced person, \
creature, object or place its own <Subject N> line, saying which <Picture N> it comes from and the features to follow. \
Name every <Picture N> the user lists there. The start and end frames are not reference images: give them no label.
- Every shot is one detailed_description, read with reference_sections in front of it. At the first appearance of each \
referenced subject in a shot, write its <Subject N> label beside its description, and describe it as its picture shows \
it.

"""

REFERENCE_FIELDS = ("subject_definitions", "summary", "retention_analysis")
BEAT_FIELDS = ("detailed_description", "overall_soundscape", "non_diegetic_music")
REFERENCE_RULES = """Use the reference table's exact angle-bracket labels in all fields. Use <Picture N> directly for visual assets, including characters and outfits. Each definition says which pictures show the reference and what it is, in the words of its supplied description; with no description, say only what kind of reference it is (a person, an outfit, an item, a location). Never write a table row's role number, name or file name, such as "Outfit 1", "Picture input 1" or a name with underscores, in any field: they are bookkeeping, not text for the video model. Summarize the shot's action and reference relationships in original concise prose. Adapt each default retention line to what remains or changes in the shot. For one take, write one set of three sections for the continuous shot across all its beats. For a relay, write a separate set for each shot. Use positive, concrete wording. The shot body is the detailed_description; it uses the same numbered labels."""
SECTION_FIELD = re.compile(
    r"^(" + "|".join((*REFERENCE_FIELDS, *BEAT_FIELDS)) + r"):[ \t]*", re.MULTILINE
)
REFERENCE_TAG = re.compile(
    r"<\s*(?:Picture|Video|Audio|Subject|Character|Item|Outfit|Location|Style|Motion)\b[^<>]*>",
    re.IGNORECASE,
)


def check_labels(text, table):
    allowed = {label for row in table for label in row["labels"]}
    for label in REFERENCE_TAG.findall(text):
        if label not in allowed:
            raise ValueError(f"The prompt uses unknown reference label {label}.")


def resolve_aliases(text, table):
    """Only explicit <alias> spans change, and dialogue remains literal."""
    aliases = {
        row["alias"].casefold(): " and ".join(row["labels"]) for row in table if row["alias"]
    }
    return re.sub(
        r"<d>.*?</d>|<[^<>\n]+>",
        lambda match: aliases.get(match[0][1:-1].casefold(), match[0]),
        text,
        flags=re.DOTALL,
    )


def check_reference_sections(text, table):
    text = text.strip()
    fields = list(SECTION_FIELD.finditer(text))
    if (
        tuple(m[1] for m in fields) != REFERENCE_FIELDS
        or fields[0].start() != 0
        or any(
            not text[m.end() : end].strip()
            for m, end in zip(fields, [*(n.start() for n in fields[1:]), len(text)], strict=True)
        )
    ):
        raise ValueError(
            "The model's reply needs nonempty subject_definitions, summary and retention_analysis, in order."
        )
    check_labels(text, table)
    return text


def reference_reply(continuity, table):
    marker = "reference_sections 1" if table and continuity == "relay" else "reference_sections"
    fields = "\n".join(f"{field}:\n..." for field in REFERENCE_FIELDS)
    more = "\nRepeat this block for each shot with its number.\n" if marker.endswith(" 1") else ""
    return f"=== {marker} ===\n{fields}\n{more}"


def reference_message(table):
    """The table as the model sees it: labels, kind, a name to match the scene's words against, description and
    retention. Aliases, file names and the placeholder names of plain pictures stay out, since the model copied them
    into the definitions ("are Outfit 1, xaden_flight_leathers:", "is Picture input 1,", take E, 10 Dec)."""
    rows = [
        {
            "labels": row["labels"],
            "kind": row["role"],
            # Kept so the scene's own words ("Xaden's leathers") can be matched; never written into the prompt.
            **({"known_as": row["name"]} if row["role"] != "reference" and row.get("name") else {}),
            "description": row.get("description") or "",
            "default_retention": row.get("default_retention") or "",
        }
        for row in table
    ]
    return "Reference table:\n" + json.dumps(rows, ensure_ascii=False, indent=2)


UNLABELLED = "whatever this picture shows"


def settings_from_options(options, shots, seconds, continuity):
    """Shot count, shot length and continuity from the cockpit options, where the nodes that own them put them:
    shot_count and the take settings from MMH3 • Long take, seconds from MMH3 • Shot settings. A bypassed Long take
    leaves no shot_count, and the cockpit then relays."""
    if "shot_count" in options:
        shots = max(1, min(MAX_SHOTS, int(options["shot_count"])))
        continuity = "one take" if options.get("take") else "relay"
    elif continuity == AUTO:
        continuity = "relay"
    if options.get("seconds"):
        seconds = float(options["seconds"])
    return shots, seconds, continuity


def reply_key(*parts, pictures=()):
    """A digest of what the model is asked (texts, settings, the pictures' pixels). Pictures come as (caption, image)."""
    digest = hashlib.sha256(json.dumps([str(part) for part in parts]).encode())
    for caption, picture in pictures:
        digest.update(f"{caption}{picture.size}{picture.mode}".encode())
        digest.update(picture.tobytes())
    return digest.hexdigest()


def remember(key, reply):
    WRITTEN.pop(key, None)
    WRITTEN[key] = reply
    while len(WRITTEN) > WRITTEN_MAX:
        WRITTEN.pop(next(iter(WRITTEN)))


def make_draft(
    shots, soundscape, music, reference_sections, reference_blocks=None, first_shot=None
):
    """Fill editable boxes once and carry writer sections internally while the inputs still match."""
    draft = {
        "shots": list(shots),
        "soundscape": soundscape,
        "music": music,
        "reference_sections": reference_sections,
        "reference_blocks": reference_blocks,
    }
    if first_shot is not None:
        draft["first_shot"] = first_shot
    draft["id"] = hashlib.sha256(json.dumps(draft, sort_keys=True).encode()).hexdigest()[:16]
    return draft


REF2VA_LINE = '- <Picture {n}> shows "{label}".'
MAX_REFERENCES = 4  # cockpit.REFERENCE_SLOTS: writer reference_N is the Long take's reference_N, <Picture N> to H3
PICTURE_SIDE = (
    1280  # longest side sent; a 1280x720 frame is about 900 tokens to Qwen 3.8's vision tower
)


def to_picture(image, socket):
    """A one-image ComfyUI IMAGE → a PIL picture scaled down to PICTURE_SIDE on its longest side."""
    if image.shape[0] != 1:
        raise ValueError(
            f"{socket} carries {image.shape[0]} images; connect one, the same one the Long take gets."
        )
    picture = Image.fromarray((image[0].cpu().numpy() * 255).clip(0, 255).astype(np.uint8))
    if max(picture.size) > PICTURE_SIDE:
        picture.thumbnail((PICTURE_SIDE, PICTURE_SIDE), Image.Resampling.LANCZOS)
    return picture


def attach_pictures(shots, start_frame, end_frame, references, labels, ref2va):
    """Every linked picture as (the name it is sent after, picture), and the user-message text that says what each is.
    reference_N keeps its socket number, so the writer's <Picture N> is the one H3 gets on the Long take."""
    linked = [reference is not None for reference in references]
    if ref2va and any(not ok for ok in linked[: linked.count(True)]):
        raise ValueError(
            "Connect references from reference_1 on without gaps, as on the Long take: they are "
            "<Picture 1>, <Picture 2> and so on in that order."
        )
    pictures, lines, named = [], [], []
    if start_frame is not None:
        pictures.append(("The start frame:", to_picture(start_frame[:1], "start_frame")))
        lines.append(START_FRAME)
    if end_frame is not None:
        pictures.append(("The end frame:", to_picture(end_frame[-1:], "end_frame")))
        lines.append(END_FRAME.format(shots=shots))
    for n, reference in enumerate(references, start=1):
        if reference is None:
            continue
        label = labels[n - 1] if n <= len(labels) else ""
        if not label:
            raise ValueError(
                f"reference_{n} is linked but line {n} of reference_labels is empty. Name what it shows "
                'there, for example "Midnight, the black horse".'
            )
        pictures.append((f"<Picture {n}>:", to_picture(reference, f"reference_{n}")))
        named.append((REF2VA_LINE if ref2va else REFERENCE).format(n=n, label=label))
    return pictures, PICTURES.format(lines="\n".join(lines + named)) if pictures else ""


def model_roots():
    roots = (
        folder_paths.get_folder_paths("LLM") if "LLM" in folder_paths.folder_names_and_paths else []
    )
    return [Path(root) for root in roots] or [Path(folder_paths.models_dir) / "LLM"]


def local_models():
    names = set()
    for root in model_roots():
        # Qwen-VL/<repo> from QwenVL-Mod, Qwen-VL/<owner>/<repo> from download_repo.
        for config in [
            *root.glob("*/config.json"),
            *root.glob("*/*/config.json"),
            *root.glob("*/*/*/config.json"),
        ]:
            names.add(config.parent.relative_to(root).as_posix())
    return sorted(names)


def catalogue_name(repo):
    """The folder download_repo fetches into, so a model has one name in the list on every machine."""
    return f"Qwen-VL/{repo}"


def model_choices():
    return [catalogue_name(LILITH_REPO)]


def local_folder(name):
    for root in model_roots():
        if (root / name / "config.json").exists():
            return root / name
    return None


def has_all_weights(folder):
    """The config arrives before the shards, so a stopped download still shows up as a folder."""
    index = folder / "model.safetensors.index.json"
    if index.exists():
        shards = set(json.loads(index.read_text())["weight_map"].values())
        return all((folder / shard).exists() for shard in shards)
    return any(folder.glob("*.safetensors"))


def model_status():
    """What the node says about each listed model."""
    status = {}
    for name in model_choices():
        size, note = CATALOGUE.get(name.removeprefix("Qwen-VL/"), (None, ""))
        folder = local_folder(name)
        on_vllm = False
        if folder and has_all_weights(folder):
            place, on_vllm = "On this machine.", vllm_server.needs_vllm(folder)
        elif size:
            place, on_vllm = (
                f"Downloads on first run, about {size} GB. On a kit pod the sync then keeps it in the kit.",
                True,
            )
        else:
            place = "Some of its weight files are missing."
        if on_vllm:
            place += " Runs on vLLM." + (
                "" if vllm_server.installed() else " First use installs it, a few minutes."
            )
        status[name] = f"{place} {note}".strip()
    return status


def fetch(repo):
    from huggingface_hub import HfApi, snapshot_download

    target = model_roots()[0] / "Qwen-VL" / repo
    target.mkdir(parents=True, exist_ok=True)
    siblings = HfApi().model_info(repo, files_metadata=True).siblings
    if siblings is None:
        raise ValueError(f"The Hub did not return a file list for {repo}.")
    needed = sum(
        file.size or 0
        for file in siblings
        if not (target / file.rfilename).exists()
        and not any(fnmatch(file.rfilename, pattern) for pattern in SKIPPED_FILES)
    )
    free = shutil.disk_usage(target).free
    if needed + DISK_MARGIN > free:
        raise ValueError(
            f"{repo} needs {needed / 1e9:.0f} GB more and only {free / 1e9:.0f} GB is free."
        )
    # Always call: it skips complete files and fetches missing ones, so an interrupted download resumes.
    snapshot_download(repo_id=repo, local_dir=str(target), ignore_patterns=SKIPPED_FILES)
    return target


def model_path(name, download_repo):
    if download_repo.strip():
        return fetch(download_repo.strip())
    folder = local_folder(name)
    repo = name.removeprefix("Qwen-VL/")
    if repo in CATALOGUE and not (folder and has_all_weights(folder)):
        return fetch(repo)
    if folder:
        return folder
    raise ValueError(
        f"No model folder {name!r} under models/LLM. Pick a listed model or use download_repo."
    )


def release():
    LOADED.clear()
    gc.collect()
    mm.soft_empty_cache()


def load(path, quantization):
    """One model at a time; ComfyUI's own models are unloaded first so a 27B model fits beside nothing."""
    from transformers import (
        AutoConfig,
        AutoModelForCausalLM,
        AutoModelForImageTextToText,
        AutoProcessor,
        AutoTokenizer,
        BitsAndBytesConfig,
    )

    key = (str(path), quantization)
    if LOADED.get("key") == key:
        return LOADED
    release()
    vllm_server.stop()
    mm.unload_all_models()
    mm.soft_empty_cache()
    device = mm.get_torch_device()
    kwargs = {"attn_implementation": "sdpa"}
    if quantization != "none (bf16)" and device.type == "cuda":
        kwargs["quantization_config"] = (
            BitsAndBytesConfig(load_in_8bit=True)
            if quantization == "8-bit"
            else BitsAndBytesConfig(
                load_in_4bit=True, bnb_4bit_quant_type="nf4", bnb_4bit_compute_dtype=torch.bfloat16
            )
        )
    else:
        kwargs["dtype"] = torch.bfloat16
    # Loading straight onto the GPU keeps a 27B model out of container RAM; it needs accelerate.
    direct = importlib.util.find_spec("accelerate") is not None
    if direct or "quantization_config" in kwargs:
        kwargs["device_map"] = str(device)
    vision = hasattr(AutoConfig.from_pretrained(path), "vision_config")
    model = (
        (AutoModelForImageTextToText if vision else AutoModelForCausalLM)
        .from_pretrained(path, **kwargs)
        .eval()
    )
    if "device_map" not in kwargs:
        model.to(device)
    processor = None
    if vision:
        try:
            processor = AutoProcessor.from_pretrained(path)
        except (OSError, ValueError):
            vision = False
    LOADED.update(
        key=key,
        model=model,
        vision=vision,
        processor=processor or AutoTokenizer.from_pretrained(path),
    )
    return LOADED


def generate(loaded, system, user, pictures, max_tokens, temperature, seed):
    model, processor, vision = loaded["model"], loaded["processor"], loaded["vision"]
    tokenizer = getattr(processor, "tokenizer", processor)
    if vision:
        content = []
        for name, picture in pictures:
            content += [{"type": "text", "text": name}, {"type": "image", "image": picture}]
        content.append({"type": "text", "text": user})
        messages = [
            {"role": "system", "content": [{"type": "text", "text": system}]},
            {"role": "user", "content": content},
        ]
    else:
        messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    text = processor.apply_chat_template(
        messages, tokenize=False, add_generation_prompt=True, enable_thinking=False
    )
    if vision:
        inputs = processor(
            text=[text], images=[picture for _, picture in pictures] or None, return_tensors="pt"
        )
    else:
        inputs = tokenizer(text, return_tensors="pt")
    inputs = {
        key: value.to(model.device) if torch.is_tensor(value) else value
        for key, value in inputs.items()
    }
    torch.manual_seed(seed)
    with torch.inference_mode():
        output = model.generate(
            **inputs,
            max_new_tokens=max_tokens,
            do_sample=True,
            temperature=temperature,
            **vllm_server.SAMPLING,
            pad_token_id=tokenizer.pad_token_id or tokenizer.eos_token_id,
        )
    reply = tokenizer.decode(output[0, inputs["input_ids"].shape[-1] :], skip_special_tokens=True)
    return reply.split("</think>")[-1].strip()


def parse(reply, shots, ref2va=False, opening=False):
    """The reply's sections. With `opening`, each shot is the opening followed by the shot's own text: the model writes
    the text every window shares once, and pasting it makes the windows open with exactly the same tokens."""
    marks = list(SECTION.finditer(reply))
    sections = {}
    for mark, following in zip(marks, [*marks[1:], None], strict=False):
        body = FENCE.sub(
            "", reply[mark.end() : following.start() if following else len(reply)]
        ).strip()
        sections[re.sub(r"\s+", " ", mark[1].lower())] = body
    missing = [str(n) for n in range(1, shots + 1) if not sections.get(f"shot {n}")]
    if ref2va and not sections.get("reference_sections"):
        raise ValueError(
            "The model's reply has no reference_sections; try another text_seed or more max_tokens. "
            f"Reply:\n{reply[:4000]}"
        )
    if missing:
        raise ValueError(
            f"The model's reply has no shot {', '.join(missing)}; try another text_seed or more max_tokens. "
            f"Reply:\n{reply[:4000]}"
        )
    if opening:
        shared = sections.get("opening", "")
        if not shared:
            raise ValueError(
                "The model's reply has no opening; try another text_seed or more max_tokens. "
                f"Reply:\n{reply[:4000]}"
            )
        for n in range(1, shots + 1):
            sections[f"shot {n}"] = f"{shared} {sections[f'shot {n}']}"
    return sections


def writer_backend(
    backend,
    openrouter_model,
    model,
    download_repo,
    quantization,
    pictures,
    max_tokens,
    temperature,
    text_seed,
    check,
    report,
    fallback,
    hosted_stats,
):
    def local_backend():
        """The model on this machine: (run, finish)."""
        path = model_path(model, download_repo)
        if pictures and not vllm_server.has_vision(path):
            raise ValueError(
                f"{path.name} reads text only, so it cannot see the linked pictures. Pick a "
                "vision-language model or unlink them."
            )
        if vllm_server.needs_vllm(path):
            release()

            def run_local(system, user, pictures):
                return vllm_server.chat(
                    path, system, user, pictures, max_tokens, temperature, text_seed, report
                )

            return run_local, vllm_server.stop
        loaded = load(path, quantization)

        def run_local(system, user, pictures):
            if pictures and not loaded["vision"]:
                raise ValueError(
                    f"{path.name} loaded without its image processor, so it cannot see the linked "
                    "pictures. Unlink them or pick another model."
                )
            return generate(loaded, system, user, pictures, max_tokens, temperature, text_seed)

        return run_local, release

    if backend == HOSTED:
        release()

        def finish():
            fallback["finish"]()

        def run(system, user, pictures):
            # The hosted model first; the local one when the request fails or its reply is not the sections asked for
            # (a refusal, say), so a missing key or a bad day at the provider never stops a queue.
            reply = None
            try:
                reply = openrouter.chat(
                    openrouter_model,
                    system,
                    user,
                    pictures,
                    max_tokens,
                    temperature,
                    text_seed,
                    report,
                    stats=hosted_stats,
                )
                check(reply)
                return reply
            except ValueError as error:
                # No reply at all is a failed request (key, HTTP, connection); a reply without the sections is a refusal.
                fallback.update(
                    why=str(error),
                    kind="request failed" if reply is None else "refused",
                    reply=reply,
                )
                report(
                    f"{openrouter_model} did not deliver ({str(error)[:300]}). Running the local model instead."
                )
            run_local, fallback["finish"] = local_backend()
            fallback["used"] = True
            return run_local(system, user, pictures)
    else:
        # Loaded on the first call, so a reused draft loads nothing.
        local = {}

        def run(system, user, pictures):
            local["run"], local["finish"] = local_backend()
            return local["run"](system, user, pictures)

        def finish():
            if "finish" in local:
                local["finish"]()

    return run, finish


def stitch_references(prompts, table, revision):
    """Write only the shared sections before Generate encodes a hand-written shot or take."""
    system = (
        skill_file("references/ref-en.txt")
        + "\n\n"
        + REFERENCE_RULES
        + "\nWrite only this one block, with these three headers, no fences. "
        "The detailed descriptions, soundscape and music are supplied verbatim by the caller.\n"
        + "\n".join(f"{field}:\n..." for field in REFERENCE_FIELDS)
    )
    user = reference_message(table) + "\n\nShot text in playback order:\n" + "\n\n".join(prompts)

    def check(reply):
        return check_reference_sections(reply, table)

    key = reply_key("reference stitching", system, user, revision)
    if key in WRITTEN:
        return check(WRITTEN[key])
    fallback = {"finish": release, "used": False, "why": None, "kind": None, "reply": None}
    run, finish = writer_backend(
        HOSTED,
        openrouter.DEFAULT_MODEL,
        catalogue_name(LILITH_REPO),
        "",
        QUANTIZATION[0],
        [],
        4096,
        0.7,
        1,
        check,
        logging.info,
        fallback,
        {},
    )
    try:
        reply = run(system, user, [])
        sections = check(reply)
        remember(key, reply)
        return sections
    finally:
        finish()


def reference_prompts_for(shots, specs, refs, continuity):
    """Keep the caller's three fields, reuse unchanged drafts, and stitch edited or manual boxes."""
    table, revision = refs["table"], refs["revision"]
    inline = [spec["inline_prompt"] for spec in specs]
    bodies = [
        resolve_aliases(
            text.replace("integrated_multimodal_description:", "detailed_description:", 1), table
        )
        for text in inline
    ]
    supplied = shots.get("reference_sections") or ""
    if supplied:
        # Sections written elsewhere (the app writes its own) are the caller's prompt: used as written, checked
        # against nothing here (they may define <Subject N> labels the table does not hold), and no model is called.
        return bodies, [supplied] if continuity == "one take" else [supplied] * len(bodies)
    for body in bodies:
        if tuple(SECTION_FIELD.findall(body)) != BEAT_FIELDS:
            raise ValueError(
                "A reference beat needs detailed_description, overall_soundscape and non_diegetic_music, in order."
            )
        check_labels(body, table)
    draft = shots.get("draft") or {}
    blocks = draft.get("reference_blocks") or {}
    first = draft.get("first_shot", max(1, shots["first_shot"]))
    offsets = [spec["index"] - first for spec in specs]
    can_reuse = (
        blocks.get("continuity") == continuity
        and blocks.get("table") == table
        and blocks.get("revision") == revision
    )
    drafted = draft.get("shots", [])
    matches = [
        can_reuse
        and 0 <= i < len(drafted)
        and text
        == compose_prompt(
            drafted[i],
            soundscape=draft["soundscape"],
            music=draft["music"],
            hoist=False,
            complete=True,
        )
        for i, text in zip(offsets, inline, strict=True)
    ]
    if continuity == "one take":
        sections = (
            check_reference_sections(blocks["sections"][0], table)
            if all(matches) and offsets == list(range(len(drafted)))
            else stitch_references(bodies, table, revision)
        )
        return bodies, [sections]
    return bodies, [
        check_reference_sections(blocks["sections"][i], table)
        if matches[n]
        else stitch_references([body], table, revision)
        for n, (i, body) in enumerate(zip(offsets, bodies, strict=True))
    ]


class MMH3ShotPromptWriter:
    """A scene in your own words → one prompt per shot box, written for a one take or a relay."""

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "scene": (
                    "STRING",
                    {
                        "multiline": True,
                        "default": "",
                        "placeholder": (
                            "What happens, in your own words and any language. Lines in quotes are spoken word for word."
                        ),
                    },
                ),
                "shots": (
                    "INT",
                    {
                        "default": 4,
                        "min": 1,
                        "max": MAX_SHOTS,
                        "tooltip": (
                            "How many shot prompts to write. Link shot_1, shot_2… to the text sockets of Shot prompts."
                        ),
                    },
                ),
                "seconds": (
                    "FLOAT",
                    {
                        "default": 12.0,
                        "min": 2.0,
                        "max": 33.0,
                        "step": 0.5,
                        "tooltip": (
                            "Length of each shot. Link Shot settings' seconds output here so the length "
                            "is set in one place."
                        ),
                    },
                ),
                "continuity": (
                    [AUTO, *CONTINUITY],
                    {
                        "tooltip": (
                            "auto follows the Long take node of this graph (relay when it is bypassed or absent); a graph queued "
                            "through the API should set it. one take writes "
                            "the beats of one continuous shot; relay writes shots that each start from the last frame of the one "
                            "before."
                        )
                    },
                ),
                "write_dialogue": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Off: only the lines you wrote are spoken. On: the model may add lines where the scene calls for "
                            "speech."
                        ),
                    },
                ),
                "model": (
                    model_choices(),
                    {
                        "tooltip": (
                            "Lilith-31B, downloaded on first use. Any other model goes in download_repo."
                        )
                    },
                ),
                "quantization": (
                    QUANTIZATION,
                    {
                        "tooltip": (
                            "8-bit and 4-bit need bitsandbytes and run slower; bf16 needs about 55 GB for a 27B model. "
                            "ComfyUI's own models are unloaded first either way. FP8 and NVFP4 checkpoints ignore this and run on "
                            "vLLM."
                        )
                    },
                ),
                "max_tokens": ("INT", {"default": 4096, "min": 256, "max": 16384}),
                "temperature": ("FLOAT", {"default": 0.7, "min": 0.1, "max": 1.5, "step": 0.05}),
                # Not named seed: the frontend gives a seed a randomize control, which would rewrite the boxes every queue.
                "text_seed": (
                    "INT",
                    {
                        "default": 1,
                        "min": 0,
                        "max": 2**32 - 1,
                        "tooltip": (
                            "Change it for different wording. With the same value and inputs ComfyUI reuses the last result "
                            "instead of running the model again."
                        ),
                    },
                ),
                # On, so the server and its prompt cache survive between runs: a kept run skips the start and most of the reading.
                "keep_model_loaded": (
                    "BOOLEAN",
                    {
                        "default": True,
                        "tooltip": (
                            "On: the model stays in VRAM between runs (about 30 GB for Lilith), so the next run starts at once "
                            "and reuses the cached prompt. Off: it is unloaded after every run, which frees the VRAM for a big "
                            "render and costs about a minute at the next run."
                        ),
                    },
                ),
            },
            "optional": {
                "download_repo": (
                    "STRING",
                    {
                        "default": "",
                        "tooltip": (
                            "A Hugging Face repo id to download into models/LLM/Qwen-VL and use instead of model."
                        ),
                    },
                ),
                # Last, so graphs saved before it existed keep their widget values in place.
                "explicit": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Off: the model keeps everything you write but picks its own wording. On: nudity, sex and violence "
                            "are described plainly and in full, with no euphemisms or cutaways."
                        ),
                    },
                ),
                # Pictures the model looks at, so the prompts describe what they show. They need a vision-language model.
                "start_frame": (
                    "IMAGE",
                    {"tooltip": "The first frame of shot 1; shot 1 starts from it."},
                ),
                "end_frame": (
                    "IMAGE",
                    {
                        "tooltip": "The last frame of the last shot; the last shot is steered to end on it."
                    },
                ),
                **{
                    f"reference_{n}": (
                        "IMAGE",
                        {
                            "tooltip": (
                                f"<Picture {n}>: a person, creature, object or set plate, named on line {n} of reference_labels. In a "
                                f"one take, connect the same image to the Long take's reference_{n} and link the draft to "
                                "Shot prompts: the shots then name the reference. In a relay it only "
                                "shapes the descriptions."
                            )
                        },
                    )
                    for n in range(1, MAX_REFERENCES + 1)
                },
                "reference_labels": (
                    "STRING",
                    {
                        "multiline": True,
                        "default": "",
                        "placeholder": (
                            "One line per reference socket, in order, naming what it shows. For example:\n"
                            "Morgan, the young woman (S1)\nMidnight, the black horse\nthe Workshop, empty"
                        ),
                    },
                ),
                # Last again, for the same reason as explicit.
                "refmods": (
                    "STRING",
                    {
                        "multiline": True,
                        "default": "",
                        "placeholder": (
                            "RefMods: the writer sees which ones this graph loads, but not what is in them. One line each on "
                            "what it shows, in the words the shots should use. For example:\n"
                            "the workshop: red bricks, broad windows, wooden benches\n"
                            "Morgan: a mechanic with short brown hair and green coveralls"
                        ),
                        "tooltip": (
                            "What each loaded RefMod shows. The loader's prompt_hint output can be linked here. The writer "
                            "then describes them the same way in every shot and writes no labels for them. To let it look, "
                            "link a still of the RefMod to a reference socket and leave the Long take's reference unlinked."
                        ),
                    },
                ),
                # Filled by the frontend at every queue and hidden there: the Long take's mode and the loaded RefMods, so a
                # change to either is a change to this node's inputs (graph_view).
                "graph_context": (
                    "STRING",
                    {
                        "default": "",
                        "tooltip": ("Set by the cockpit when the graph is queued. Leave it empty."),
                    },
                ),
                # Last, so graphs saved before it existed keep their widget values in place.
                "backend": (
                    BACKENDS,
                    {
                        "default": HOSTED,
                        "tooltip": (
                            "OpenRouter sends the request to the hosted model below (Grok 4.7 by default) and needs an API key "
                            "(OPENROUTER_API_KEY); the scene and the pictures leave this machine. "
                            "If it fails, or its reply is not the sections asked for, the local model above writes instead. "
                            "local runs the model above on this machine only."
                        ),
                    },
                ),
                "openrouter_model": (
                    "STRING",
                    {
                        "default": openrouter.DEFAULT_MODEL,
                        "tooltip": (
                            "The OpenRouter model id used when backend is OpenRouter, for example x-ai/grok-4.7. "
                            "max_tokens, temperature and text_seed apply as they do locally."
                        ),
                    },
                ),
                # Last, so graphs saved before it existed keep their widget values in place.
                "mode": (
                    MODES,
                    {
                        "default": VIDEO_MODE,
                        "tooltip": (
                            "video shots: H3 video prompts, one per shot, as always. H3 Image: still-image prompts for "
                            "MiniMax-H3-Image with its h3-image-prompt-writing skill. shots is then how many different prompts "
                            "(1 to 3), each in a shot_N output with its aspect ratio in aspect_ratio (the first) and text (all). "
                            "Linked reference_N pictures become <Picture N>, and the job an edit. seconds, continuity, dialogue, "
                            "start_frame, end_frame and RefMods do not apply."
                        ),
                    },
                ),
                # Last, so graphs saved before it existed keep their widget values in place.
                "references": (
                    "MMH3_REFERENCES",
                    {
                        "tooltip": (
                            "From MMH3 • References: the numbered assets, saved text and start and end frame "
                            "reach the writer through this one wire; the writer's own picture and frame sockets win where linked."
                        )
                    },
                ),
                "options": (
                    "MMH3_OPTIONS",
                    {
                        "tooltip": (
                            "The cockpit options wire. Linked, shot count and continuity come from MMH3 • Long take and the shot "
                            "length from MMH3 • Shot settings, and the shots, seconds and continuity widgets here are ignored."
                        )
                    },
                ),
            },
            "hidden": {"unique_id": "UNIQUE_ID", "prompt": "PROMPT"},
        }

    # reference_sections last, so links saved from graphs before it keep their output slots.
    # aspect_ratio after that, for the same reason: only H3 Image mode fills it.
    # draft last of all: the whole run on one wire, for Shot prompts' draft input.
    RETURN_TYPES = ("STRING",) * (MAX_SHOTS + 5) + ("MMH3_DRAFT",)
    RETURN_NAMES = (
        *[f"shot_{n}" for n in range(1, MAX_SHOTS + 1)],
        "soundscape",
        "music",
        "text",
        "reference_sections",
        "aspect_ratio",
        "draft",
    )
    FUNCTION = "write"
    CATEGORY = "MMH3/Cockpit"

    def write(
        self,
        scene,
        shots,
        seconds,
        continuity,
        write_dialogue,
        model,
        quantization,
        max_tokens,
        temperature,
        text_seed,
        keep_model_loaded,
        download_repo="",
        explicit=False,
        start_frame=None,
        end_frame=None,
        reference_labels="",
        refmods="",
        graph_context="",
        backend=HOSTED,
        openrouter_model=openrouter.DEFAULT_MODEL,
        mode=VIDEO_MODE,
        unique_id=None,
        prompt=None,
        references=None,
        options=None,
        **sockets,
    ):
        if not scene.strip():
            raise ValueError("Describe the scene first.")
        image = mode == IMAGE_MODE
        if options is not None and not image:
            shots, seconds, continuity = settings_from_options(options, shots, seconds, continuity)
        labels = [line.strip() for line in reference_labels.splitlines()]
        slots = [sockets.get(f"reference_{n}") for n in range(1, MAX_REFERENCES + 1)]
        references = references or {}
        table = references.get("table", [])
        revision = references.get("revision", [])
        first = None
        if start_frame is None:
            start_frame = references.get("start_frame")
        if end_frame is None:
            end_frame = references.get("end_frame")
        if image:
            if not 1 <= shots <= MAX_IMAGE_PROMPTS:
                raise ValueError(
                    f"H3 Image mode writes 1 to {MAX_IMAGE_PROMPTS} prompts; shots is {shots}."
                )
            ref2va, refmod_text = False, ""
            if not any(slot is not None for slot in slots) and references.get("pictures"):
                # Pictures connected through MMH3 • References, labelled from its table, unless the writer's own
                # reference sockets are linked.
                named = [row for row in table if row["role"] == "reference"]
                slots, labels = [], []
                for n, batch in enumerate(references["pictures"]):
                    label = (named[n].get("description") if n < len(named) else "") or UNLABELLED
                    for index in range(batch.shape[0]):
                        slots.append(batch[index : index + 1])
                        labels.append(label)
            pictures, picture_lines = image_pictures(labels, slots)
        else:
            view = graph_view(graph_context, prompt, continuity)
            if continuity == AUTO:
                continuity = view["continuity"]
            hand_over, beat_seconds, first = writer_timing(
                shots, seconds, continuity, options, view, prompt
            )
            if beat_seconds:
                shots = len(beat_seconds)
            ref2va = bool(table) or (
                continuity == "one take"
                and any(slot is not None for slot in slots)
                and view["take_references"] is not False
            )
            refmod_text = refmod_lines(
                view["refmods"], [line.strip() for line in refmods.splitlines() if line.strip()]
            )
            pictures, picture_lines = attach_pictures(
                shots, start_frame, end_frame, slots, labels, ref2va and not table
            )
            if table:
                picture_lines = "\n\n".join(filter(None, [picture_lines, reference_message(table)]))

        def check(reply):
            if image:
                return parse_image(reply, shots)
            sections = parse(reply, shots, ref2va and not table, opening=True)
            if table:
                missing = [key for key in ("soundscape", "music") if not sections.get(key)]
                if missing:
                    raise ValueError(f"The model's reply has no {', '.join(missing)}.")
                keys = (
                    ["reference_sections"]
                    if continuity == "one take"
                    else [f"reference_sections {n}" for n in range(1, shots + 1)]
                )
                sections["reference_blocks"] = {
                    "table": table,
                    "revision": revision,
                    "continuity": continuity,
                    "sections": [
                        check_reference_sections(sections.get(key, ""), table) for key in keys
                    ],
                }
                for key in ["soundscape", "music", *(f"shot {n}" for n in range(1, shots + 1))]:
                    check_labels(sections.get(key, ""), table)
            return sections

        def report(text):
            logging.info(f"MMH3 writer: {text}")
            if unique_id is not None:
                PromptServer.instance.send_progress_text(text, unique_id)

        fallback: dict[str, Any] = {
            "finish": release,
            "used": False,
            "why": None,
            "kind": None,
            "reply": None,
        }
        hosted_stats = {}
        began = time.time()
        if image:
            system = image_system_prompt(bool(pictures))
            user = image_run_message(scene, shots, explicit, picture_lines)
            report(
                f"Writing {shots} H3 Image prompt{'' if shots == 1 else 's'}{' (edit)' if pictures else ''}."
            )
        else:
            system = system_prompt(
                continuity, ref2va, bool(refmod_text), reference_table=bool(table)
            )
            user = run_message(
                scene,
                shots,
                seconds,
                continuity,
                write_dialogue,
                explicit,
                picture_lines,
                refmod_text,
                hand_over,
                beat_seconds,
            )
            report(
                f"Writing {shots} shots ({continuity}{', Ref2VA' if ref2va else ''}{', RefMods' if refmod_text else ''})."
            )
        key = reply_key(
            backend,
            openrouter_model if backend == HOSTED else "",
            model,
            download_repo,
            quantization,
            mode,
            shots,
            max_tokens,
            temperature,
            text_seed,
            explicit,
            system,
            user,
            revision,
            pictures=pictures,
        )
        if key in WRITTEN:
            reply = WRITTEN[key]
            sections = check(reply)
            report(
                "Same brief, cast, settings and text_seed as an earlier run: reusing its draft. Change text_seed "
                "for a new one."
            )
            telemetry.record(
                "mmh3.writer.reused",
                "reused an earlier draft",
                brief=scene,
                shots=shots,
                seed=text_seed,
                mode=mode,
            )
            return self.outputs(image, sections, shots, first)
        run, finish = writer_backend(
            backend,
            openrouter_model,
            model,
            download_repo,
            quantization,
            pictures,
            max_tokens,
            temperature,
            text_seed,
            check,
            report,
            fallback,
            hosted_stats,
        )
        try:
            reply = run(system, user, pictures)
            sections = check(reply)
            remember(key, reply)
        except mm.InterruptProcessingException:
            finish()  # a server may still be generating, and nobody is reading
            raise
        except Exception as error:
            # Nobody wrote the run: the local model failed or refused too (or the only model chosen did).
            telemetry.record(
                "mmh3.writer.error",
                f"no model wrote the run: {str(error)[:200]}",
                level="error",
                started=began,
                error=str(error),
                hosted_model=openrouter_model if backend == HOSTED else None,
                backend=backend,
                brief=scene,
                shots=shots,
                continuity=continuity,
                seed=text_seed,
                fallback_kind=fallback["kind"],
                fallback_error=fallback["why"],
                hosted_reply=fallback["reply"],
                mode=mode,
            )
            raise
        finally:
            # The local model is the hosted one's safety net, not the default: after it has stood in for a run it is
            # stopped whatever keep_model_loaded says, so its VRAM goes back to the renders.
            if not keep_model_loaded or (backend == HOSTED and fallback["used"]):
                finish()
        served = "local" if backend != HOSTED or fallback["used"] else "hosted"
        info = dict(
            served_by=served,
            backend=backend,
            hosted_model=openrouter_model if backend == HOSTED else None,
            local_model=model if served == "local" else None,
            brief=scene,
            shots=shots,
            continuity=continuity,
            seed=text_seed,
            hosted_provider=hosted_stats.get("provider"),
            hosted_cost=hosted_stats.get("cost"),
            hosted_seconds=hosted_stats.get("total_s"),
            pictures=len(pictures),
            mode=mode,
        )
        if backend == HOSTED and fallback["used"]:
            telemetry.record(
                "mmh3.writer.fallback",
                f"{openrouter_model} {fallback['kind']}; {served} model wrote the run",
                level="warn",
                started=began,
                fallback_kind=fallback["kind"],
                fallback_error=fallback["why"],
                hosted_reply=fallback["reply"],
                **info,
            )
        else:
            telemetry.record(
                "mmh3.writer.run", f"{served} model wrote the run", started=began, **info
            )
        return self.outputs(image, sections, shots, first)

    @staticmethod
    def outputs(image, sections, shots, first_shot=None):
        texts = [
            sections.get(f"shot {n}", "") if n <= shots else "" for n in range(1, MAX_SHOTS + 1)
        ]
        if image:
            ratios = [sections[f"aspect {n}"] for n in range(1, shots + 1)]
            text = "\n\n".join(
                f"=== prompt {n} (aspect ratio {ratios[n - 1]}) ===\n{texts[n - 1]}"
                for n in range(1, shots + 1)
            )
            return (*texts, "", "", text, "", ratios[0], make_draft(texts[:shots], "", "", ""))
        soundscape, music = sections.get("soundscape", ""), sections.get("music", "")
        text = format_prompt_file(
            {"soundscape": soundscape, "music": music},
            [
                {"index": n, "text": texts[n - 1], "seed_offset": 0, "seconds": 0}
                for n in range(1, shots + 1)
            ],
        )
        references_text = (
            "" if sections.get("reference_blocks") else sections.get("reference_sections", "")
        )
        return (
            *texts,
            soundscape,
            music,
            text,
            references_text,
            "",
            make_draft(
                texts[:shots],
                soundscape,
                music,
                references_text,
                sections.get("reference_blocks"),
                first_shot,
            ),
        )
