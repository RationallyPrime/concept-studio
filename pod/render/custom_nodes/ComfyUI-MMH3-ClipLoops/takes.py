"""One take: the selected shots become the beats of a single H3 latent, sampled in one pass through H3Forge's
context windows, one window per beat. Motion, sound and the room run on through what would have been seams;
nothing crosses them as a decoded frame. A one-beat take is a single unwindowed pass. With reference images (set
plates, say) every window sees them, through H3Forge's Reference Pipe."""

import importlib
import inspect
import itertools
import math
import re
import sys

import comfy.model_management as mm
import nodes
from comfy_extras.nodes_minimax_h3 import (
    MiniMaxH3AddGuide,
    MiniMaxH3ReferenceToVideo,
    _empty_av_latent,
    video_latent_t,
)

from . import bridge

FPS = 24
FRAMES_PER_CYCLE, LATENTS_PER_CYCLE = 17, 5


def forge_module(name):
    """A module of the installed ComfyUI-H3Forge pack, found through the node it registered."""
    node = nodes.NODE_CLASS_MAPPINGS.get("H3ForgeContextWindows")
    if node is None:
        # A ValueError, so validate-only runs report it like any other setup problem.
        raise ValueError("One take needs ComfyUI-H3Forge (H3 Forge — Chained A/V Context Windows).")
    return importlib.import_module(f"{sys.modules[node.__module__].__package__}.{name}")


def cap_latents(seconds):
    """The longest window, in latents, whose frame count stays within `seconds` on H3's 17k + 5 grid."""
    frames = max(5, math.floor(seconds * FPS))
    while frames % FRAMES_PER_CYCLE != 5:
        frames -= 1
    return video_latent_t(frames)


def latent_seconds(latents):
    return latents * FRAMES_PER_CYCLE / LATENTS_PER_CYCLE / FPS


def window_size(latent_t, count, overlap):
    """The shortest window that lets `count` evenly spread windows overlap by at least `overlap` latents."""
    if count == 1:
        return latent_t
    size = math.ceil((latent_t + (count - 1) * overlap) / count)
    return min(latent_t, -(-size // LATENTS_PER_CYCLE) * LATENTS_PER_CYCLE)


def overlap_latents(settings):
    return max(1, round(settings["overlap_seconds"] * FPS * LATENTS_PER_CYCLE / FRAMES_PER_CYCLE))


def plan_take(frames, seconds, settings):
    """Windows for a take: one per beat, sized from the take and the overlap, checked so every beat owns its
    window. `seconds` are the beats' lengths; only their proportions matter to the prompt cuts."""
    context, prompt = forge_module("context"), forge_module("prompt")
    latent_t, count = video_latent_t(frames), len(seconds)
    overlap = overlap_latents(settings)
    window = window_size(latent_t, count, overlap)
    cap = cap_latents(settings["max_window_seconds"])
    if window > cap:
        raise ValueError(
            f"Each of the {count} windows would run {latent_seconds(window):.1f} s, past the "
            f"{settings['max_window_seconds']:g} s maximum. Add a beat or shorten the beats."
        )
    ranges, cuts = prompt.segment_ranges(latent_t, count, [str(s) for s in seconds])
    plan = {
        "frames": frames,
        "latent_t": latent_t,
        "count": count,
        "window": window,
        "overlap": overlap if count > 1 else 0,
        "stagger": bool(settings["stagger"]) and count > 1,
        "freenoise": bool(settings["freenoise"]),
        "ranges": [list(r) for r in ranges],
        "frame_cuts": cuts,
    }
    if count == 1:
        return {**plan, "starts": [0]}
    if settings["stagger"] and window - overlap < 3:
        raise ValueError(
            "The beats are too short for staggered windows; lengthen them or lower the overlap."
        )
    max_phase = context.max_stagger_phase(window, overlap) if plan["stagger"] else 0
    starts = context.window_starts(latent_t, window, overlap, 0, max_phase)
    owners = [context._beat_for_window(start, start + window, ranges) for start in starts]
    if owners != list(range(count)):
        raise ValueError(
            "The beats are too uneven for one window each (windows would carry beats "
            f"{[o + 1 for o in owners]}). Make the beat lengths closer."
        )
    # Windows round up to the latent cadence, so they share at least the overlap asked for, often a little more.
    shared = min(window - (b - a) for a, b in itertools.pairwise(starts))
    return {**plan, "starts": starts, "shared": shared}


def refine_plan(plan, settings):
    """Refinement runs at the upscaled size, so its windows stay short enough to fit, however long the take's are."""
    cap, count = cap_latents(settings["refine_window_seconds"]), plan["count"]
    if plan["latent_t"] <= cap and count == 1:
        return {**plan, "window": plan["latent_t"], "overlap": 0, "stagger": False}
    overlap = overlap_latents(settings)
    # Windows must exceed the overlap they share; if even the smallest such window is past the cap, no count helps.
    if -(-(overlap + 1) // LATENTS_PER_CYCLE) * LATENTS_PER_CYCLE > cap:
        raise ValueError(
            f"Refinement windows of at most {settings['refine_window_seconds']:g} s cannot overlap by "
            f"{settings['overlap_seconds']:g} s. Raise the refinement window or lower the overlap."
        )
    count = max(count, 2)
    while window_size(plan["latent_t"], count, overlap) > cap:
        count += 1
    window = window_size(plan["latent_t"], count, overlap)
    return {
        **plan,
        "count": count,
        "window": window,
        "overlap": overlap,
        "stagger": bool(settings["stagger"]) and window - overlap >= 3,
    }


def seam_frames(plan):
    """Pixel frame of each beat's last frame: where its end keyframe goes, and what Generate saves for anchoring."""
    return [cut - 1 for cut in plan["frame_cuts"][1:-1]] + [plan["frames"] - 1]


def describe(plan, width, height, refine=None, scale=None, frozen=None, steps=30):
    count, window, overlap = plan["count"], plan["window"], plan.get("shared", plan["overlap"])
    lines = [
        f"One take: {plan['frames']} frames ({plan['frames'] / FPS:.1f} s) at {width}×{height}, "
        + (
            f"{count} windows of {latent_seconds(window):.1f} s overlapping {latent_seconds(overlap):.1f} s"
            f"{', staggered' if plan['stagger'] else ''}{', FreeNoise' if plan['freenoise'] else ''}."
            if count > 1
            else "one unwindowed pass."
        )
    ]
    if frozen:
        lines.append(
            f"Frozen hand-over: {frozen[0]} steps shared, then the later windows are redone after each "
            f"hand-over whose draft reads badly (latents {', '.join(str(b) for b in frozen[1])}; at most "
            f"{1 + frozen[0] * (count - 1) / steps:.1f}× the steps)."
        )
    for beat, (cut, end) in enumerate(
        zip(plan["frame_cuts"], plan["frame_cuts"][1:], strict=False), 1
    ):
        lines.append(
            f"  beat {beat}: {cut / FPS:.1f}–{end / FPS:.1f} s"
            + (f", window {beat}" if count > 1 else "")
        )
    if refine is not None:
        size = f" at {round(width * scale)}×{round(height * scale)}" if scale else ""
        lines.append(
            f"Refinement{size}: "
            + (
                f"{refine['count']} windows of {latent_seconds(refine['window']):.1f} s."
                if refine["count"] > 1
                else "one unwindowed pass."
            )
        )
    return lines


def reference_prompts(prompts):
    """Ref2VA calls the description field detailed_description; the sound and music fields keep their names."""
    return [
        re.sub(r"^integrated_multimodal_description:", "detailed_description:", text)
        for text in prompts
    ]


def sent_text(prompts, references, sections):
    """What the take was conditioned on, for the record: the shared sections once, then each beat as encoded."""
    if not (references or sections):
        return "\n\n".join(prompts)
    return "\n\n".join(
        [sections, *reference_prompts(prompts)] if sections else reference_prompts(prompts)
    )


def reference_lines(references, sections):
    if not (references or sections):
        return []
    labels = f"<Picture 1>–<Picture {len(references)}>" if len(references) > 1 else "<Picture 1>"
    return [
        (
            f"References: {len(references)} image{'s' * (len(references) > 1)} as {labels}"
            if references
            else "References: none, only the shared sections"
        )
        + "; the beats are Ref2VA texts (detailed_description)."
    ]


def check_references(sections, prompts, count):
    """The images reach the model only through their labels, so every connected image must be named."""
    if count and "H3ForgeReferencePipePrompt" not in nodes.NODE_CLASS_MAPPINGS:
        raise ValueError(
            "Reference images in a take need ComfyUI-H3Forge (H3 Forge — Reference Pipe Timeline Prompt)."
        )
    text = "\n".join([sections, *prompts])
    missing = [f"<Picture {n}>" for n in range(1, count + 1) if f"<Picture {n}>" not in text]
    if missing:
        raise ValueError(
            f"Name every reference image in reference_sections or the prompts; {', '.join(missing)} "
            "is not mentioned."
        )


def take_condition(
    text_encoder,
    vae,
    prompts,
    seconds,
    width,
    height,
    frames,
    guides,
    options,
    references=(),
    sections="",
    refpack=None,
):
    """One encoding per beat, combined into H3Forge's timeline conditioning, then each guide image anchored at its
    pixel frame. Every window sees every guide at its place in the take. With references or shared reference
    sections, the beats are Ref2VA texts: the sections lead each one and the images are prepared once for all.
    With a RefPack set (from MMH3 • References), the prompts are already compiled against it and its cached
    references are used as they are, with no VAE calls. A relay shot is a one-beat take."""
    if refpack is not None:
        from .references import refpack_condition

        positive, latent, _ = refpack_condition(
            text_encoder, refpack, prompts, seconds, width, height, frames
        )
        frame_count = latent["samples"].tensors[0].shape[2]
        if frame_count != video_latent_t(frames):
            raise RuntimeError(
                f"The take was planned for {frames} frames but H3 allocated {frame_count} latents."
            )
    elif references or sections:
        texts = reference_prompts(prompts)
        images = {f"ref_image_{n}": image for n, image in enumerate(references, 1)}
        if len(texts) == 1:
            positive, latent = MiniMaxH3ReferenceToVideo.execute(
                text_encoder,
                "\n\n".join(t for t in (sections, texts[0]) if t),
                width,
                height,
                frames,
                ref_image_size="match",
                vae=vae,
                ref_images=images,
            )
        else:
            forge = nodes.NODE_CLASS_MAPPINGS["H3ForgeReferencePipePrompt"]()
            positive, latent = forge.encode(
                text_encoder,
                "\n|\n".join(text.replace("|", "\\|") for text in texts),
                width,
                height,
                frames,
                ref_image_size="match",
                vae=vae,
                global_prompt=sections,
                segment_durations=",".join(str(s) for s in seconds),
                delimiter="|",
                **images,
            )
        frame_count = latent["samples"].tensors[0].shape[2]
        if frame_count != video_latent_t(frames):
            raise RuntimeError(
                f"The take was planned for {frames} frames but H3 allocated {frame_count} latents."
            )
    else:
        if len(prompts) == 1:
            positive = text_encoder.encode_from_tokens_scheduled(text_encoder.tokenize(prompts[0]))
        else:
            positive = forge_module("prompt").combine_conditioning_segments(
                [
                    text_encoder.encode_from_tokens_scheduled(text_encoder.tokenize(text))
                    for text in prompts
                ],
                [str(s) for s in seconds],
            )
        latent, frame_count = _empty_av_latent(width, height, frames)
        if frame_count != frames:
            raise RuntimeError(
                f"The take was planned for {frames} frames but H3 allocated {frame_count}."
            )
    # The bridge (MMH3 • Models) works on the encoded text, before the guides attach their frames.
    positive = bridge.apply(positive, options.get("semantic_bridge"))
    for frame, image in guides:
        positive = MiniMaxH3AddGuide.execute(positive, latent, frame, vae=vae, image=image)[0]
    if options.get("offload_text_encoder", False):
        mm.unload_model_and_clones(text_encoder.patcher)
    return positive, latent


def frozen_bounds(plan):
    """Where each earlier window hands over to the next, as a video latent index, from the window plan: the end
    of the earlier window as planned. One cadence earlier, takes with a control network came out as one small
    pattern repeated over the picture after each hand-over (parapet take, 544x960, 23 Nov 2026). The clean takes of
    that test were staggered: on later steps an inner window starts up to a cadence later than planned, so the
    bound then lies a little inside it."""
    return [start + plan["window"] for start in plan["starts"][:-1]]


# The share of the steps that runs once for the whole take when frozen_steps is automatic. The splits that rendered
# clean were 16 of 30, 4 of 8 and 3 of 6 (Pika Flex); 8 of 30 did not.
AUTO_FROZEN_SHARE = 0.52


def frozen_hand_overs(plan, settings, steps):
    """(frozen steps, bounds) for the frozen hand-over, or None when it is off or the take has one window. A
    negative setting is automatic: about half the steps. A take saved before the setting existed has none and stays
    off. Raises ValueError when the setting cannot work on this plan, so a bad value fails before any sampling."""
    frozen = int(settings.get("frozen_steps", 0) or 0)
    if frozen < 0:
        frozen = round(steps * AUTO_FROZEN_SHARE) if steps > 1 else 0
    if frozen <= 0 or plan["count"] == 1:
        return None
    if frozen >= steps:
        raise ValueError(
            f"Frozen steps ({frozen}) must be fewer than the {steps} generation steps; "
            f"{max(1, steps // 2)} of {steps} is a good start, 0 turns it off."
        )
    bounds = frozen_bounds(plan)
    for bound, later in zip(bounds, plan["starts"][1:], strict=False):
        if not later < bound < plan["latent_t"]:
            raise ValueError(
                "The windows share too little for a frozen hand-over (the later window must start "
                "before the earlier one ends). Raise the overlap or set frozen steps to 0."
            )
    return frozen, bounds


def windowed(model, plan):
    """The model with H3Forge's context windows for this plan; a one-window plan samples the model as it is."""
    if plan["count"] == 1:
        return model
    forge = nodes.NODE_CLASS_MAPPINGS["H3ForgeContextWindows"]()
    return forge.patch(
        model,
        window_frames=plan["window"],
        overlap_frames=plan["overlap"],
        stagger=plan["stagger"],
        blend="pyramid",
        segment_seams="blend",
        freenoise=plan["freenoise"],
        **handoff(forge),
    )[0]


def handoff(forge):
    """One-way handoff for the overlaps, when the installed H3Forge has it: the earlier window alone writes
    each shared latent and the next window reads that estimate at half noise, so the two never average into
    a soft, shimmering dissolve. An older H3Forge blends as before."""
    if "handoff" not in inspect.signature(forge.patch).parameters:
        return {}
    return {"handoff": "lead", "lead": 0.5}


def guidance(model, negatives, options, needed=True):
    """H3Forge's function that gives the NAG node on `model`'s line its negatives, or None when there is nothing
    to guide with: no negative text, a validate-only run, or (unless `needed`) no NAG node on the line.

    H3 samples at CFG 1, where a negative only acts through NAG, so when the negatives are `needed` and NAG is
    off, the run goes ahead and the log says the negatives were not used. Encodes nothing, so it is cheap to call before any file is moved."""
    if not any((text or "").strip() for text in negatives):
        return None
    forge = sys.modules.get(
        getattr(nodes.NODE_CLASS_MAPPINGS.get("H3ForgeNAG"), "__module__", None)
    )
    supply = getattr(forge, "nag_with_negatives", None)
    if forge is None or supply is None:
        if not needed:
            return None
        raise ValueError(
            "A shot has a negative prompt, which needs a ComfyUI-H3Forge with per-shot negatives "
            "(2026-11-30 or later). Update it or clear the negatives."
        )
    if model is None or options.get("validate_only"):
        return None
    if forge.nag_settings(model) is None:
        # NAG switched off (on H3 Forge Guidance, say) is a choice, not a mistake: the run goes ahead and says so.
        if needed:
            print(
                "[MMH3] A shot has a negative prompt, but NAG is not on the model line into this node, so the "
                "negative has no effect on this run. Turn NAG on in H3 Forge Guidance to use it."
            )
        return None
    return supply


def guided(model, text_encoder, negatives, options, needed=True):
    """The model guided away from `negatives`, one text per beat of the sampling that follows ('' for none),
    through the H3 Forge NAG node on its line. That node holds the settings; this gives it each beat's own
    negative, so a window is guided by the negative written under its positive. With nothing to guide with (see
    `guidance`) the model is returned as it is. The text encoder is left loaded: the positives are encoded next."""
    supply = guidance(model, negatives, options, needed)
    if supply is None:
        return model
    texts = [(text or "").strip() for text in negatives]
    encoded = {
        text: text_encoder.encode_from_tokens_scheduled(text_encoder.tokenize(text))[0][0]
        for text in dict.fromkeys(texts)
        if text
    }
    return supply(model, [encoded.get(text) for text in texts])
