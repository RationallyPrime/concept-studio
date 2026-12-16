"""One take: the selected shots become the beats of a single H3 latent, sampled in one pass through H3Forge's
context windows, one window per beat. Motion, sound and the room run on through what would have been seams;
nothing crosses them as a decoded frame. A one-beat take is a single unwindowed pass. With reference images (set
plates, say) every window sees them, through H3Forge's Reference Pipe."""

import importlib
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
    align_frame_count,
    video_latent_t,
)

FPS = 24
FRAMES_PER_CYCLE, LATENTS_PER_CYCLE = 17, 5
DRAFT_FRAMES = 124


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


def minimum_overlap_frames(settings):
    return math.ceil(settings["overlap_seconds"] * FPS - 1e-9)


def take_timing(overrides, frames_per_shot, draft=False):
    """Resolve the shot settings and beat overrides into the single take's frame count."""
    default = align_frame_count(frames_per_shot) / FPS
    seconds = [value or default for value in overrides]
    if draft:
        seconds = [min(value, DRAFT_FRAMES / FPS) for value in seconds]
    return align_frame_count(max(5, round(sum(seconds) * FPS))), seconds


def segment_weights(seconds, frames):
    """H3Forge uses ratios. Recover the app's integer frames so decimal seconds cannot break a tie."""
    counts = [round(value * FPS) for value in seconds]
    if sum(counts) == frames and [count / FPS for count in counts] == list(seconds):
        return counts
    return seconds


def beat_window_settings(layouts):
    return {
        "window": max(hi - lo for layout in layouts for lo, hi in layout),
        "overlap": min(
            (hi - lo for layout in layouts for (_, hi), (lo, _) in itertools.pairwise(layout)),
            default=0,
        ),
        "stagger": len(layouts) > 1,
        "beat_layouts": layouts,
    }


def plan_take(frames, seconds, settings):
    """Windows for a take: one per beat, sized from the take and the overlap, checked so every beat owns its
    window. `seconds` are the beats' lengths; only their proportions matter to the prompt cuts."""
    context, prompt = forge_module("context"), forge_module("prompt")
    latent_t, count = video_latent_t(frames), len(seconds)
    ranges, cuts = prompt.segment_ranges(latent_t, count, segment_weights(seconds, frames))
    if settings.get("window_per_beat"):
        timeline = forge_module("timeline")
        cap = min(settings["max_window_seconds"], timeline.TRAINED_MAX_SECONDS)
        cap_frames = timeline.frames_for_latents(timeline.cap_latents_for_seconds(cap))
        beat_layouts = context.plan_beat_windows(
            [0, *(hi for _, hi in ranges)],
            minimum_overlap_frames(settings),
            cap_frames,
            settings["stagger"],
        )
        return {
            "frames": frames,
            "latent_t": latent_t,
            "count": count,
            **beat_window_settings(beat_layouts),
            "freenoise": bool(settings["freenoise"]),
            "frame_cuts": cuts,
        }
    overlap = overlap_latents(settings)
    window = window_size(latent_t, count, overlap)
    cap = cap_latents(settings["max_window_seconds"])
    if window > cap:
        raise ValueError(
            f"Each of the {count} windows would run {latent_seconds(window):.1f} s, past the "
            f"{settings['max_window_seconds']:g} s maximum. Add a beat or shorten the beats."
        )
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
    cap_seconds = settings["refine_window_seconds"]
    layouts = plan.get("window_layouts")
    if layouts:
        timeline = forge_module("timeline")
        cap_seconds = min(cap_seconds, timeline.TRAINED_MAX_SECONDS)
        cap_frames = timeline.frames_for_latents(cap_latents(cap_seconds))
        minimum_frames = minimum_overlap_frames(settings)
        if not settings["stagger"]:
            layouts = layouts[:1]
        if all(
            window["length_frames"] <= cap_frames
            and (not index or window["overlap_frames"] >= minimum_frames)
            for layout in layouts
            for index, window in enumerate(layout)
        ):
            boundaries = forge_module("prompt").video_frame_boundaries(plan["latent_t"])
            latents = {frame: index for index, frame in enumerate(boundaries)}
            bounds = tuple(
                tuple(
                    (
                        latents[window["start_frame"]],
                        latents[window["start_frame"] + window["length_frames"]],
                    )
                    for window in layout
                )
                for layout in layouts
            )
            return {**plan, **beat_window_settings(bounds)}
    cap, count = cap_latents(cap_seconds), plan["count"]
    if plan["latent_t"] <= cap and count == 1:
        return {**plan, "window": plan["latent_t"], "overlap": 0, "stagger": False}
    overlap = (
        forge_module("context").overlap_latents_for_frames(minimum_overlap_frames(settings))
        if layouts
        else overlap_latents(settings)
    )
    if layouts and overlap >= plan["latent_t"]:
        raise ValueError(
            f"Refinement overlap of {settings['overlap_seconds']:g} s fills the take on the H3 frame grid. "
            "Lower the overlap."
        )
    # Windows must exceed the overlap they share; if even the smallest such window is past the cap, no count helps.
    if -(-(overlap + 1) // LATENTS_PER_CYCLE) * LATENTS_PER_CYCLE > cap:
        raise ValueError(
            f"Refinement windows of at most {cap_seconds:g} s cannot overlap by "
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


def window_layouts(plan):
    """The sampled per-beat layouts as decoded frame offsets, lengths and incoming overlaps."""
    frames = forge_module("prompt").video_frame_boundaries(plan["latent_t"])
    return [
        [
            {
                "start_frame": frames[lo],
                "length_frames": frames[hi] - frames[lo],
                "overlap_frames": frames[bounds[index - 1][1]] - frames[lo] if index else 0,
            }
            for index, (lo, hi) in enumerate(bounds)
        ]
        for bounds in plan["beat_layouts"]
    ]


def refinement_description(plan):
    if "beat_layouts" in plan and plan["count"] > 1:
        layouts = window_layouts(plan)
        sizes = ", ".join(
            f"{max(layout[index]['length_frames'] for layout in layouts) / FPS:.2f} s"
            for index in range(plan["count"])
        )
        return f"{plan['count']} per-beat windows (maximum lengths {sizes})."
    if plan["count"] > 1:
        return f"{plan['count']} windows of {latent_seconds(plan['window']):.1f} s."
    return "one unwindowed pass."


def describe(plan, width, height, refine=None, scale=None, frozen=None, steps=30):
    count, window, overlap = plan["count"], plan["window"], plan.get("shared", plan["overlap"])
    layout = window_layouts(plan) if "beat_layouts" in plan else None
    modifiers = (
        (
            (f", staggered ({len(layout)} layouts)" if plan["stagger"] else "")
            + (", FreeNoise" if count > 1 and plan["freenoise"] else "")
        )
        if layout
        else ""
    )
    lines = [
        f"One take: {plan['frames']} frames ({plan['frames'] / FPS:.1f} s) at {width}×{height}, "
        + (
            f"{count} beat window{'s' if count > 1 else ''}{modifiers}."
            if layout
            else f"{count} windows of {latent_seconds(window):.1f} s overlapping {latent_seconds(overlap):.1f} s"
            f"{', staggered' if plan['stagger'] else ''}{', FreeNoise' if plan['freenoise'] else ''}."
            if count > 1
            else "one unwindowed pass."
        )
    ]
    if layout is not None:
        for phase, bounds in enumerate(layout):
            sizes = [
                f"{index}: start {b['start_frame'] / FPS:.2f} s, "
                f"length {b['length_frames'] / FPS:.2f} s, "
                f"overlap {b['overlap_frames'] / FPS:.2f} s"
                for index, b in enumerate(bounds, 1)
            ]
            lines.append(f"  Layout {phase + 1} · " + " | ".join(sizes))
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
        lines.append(f"Refinement{size}: " + refinement_description(refine))
    return lines


def reference_prompts(prompts):
    """Ref2VA calls the description field detailed_description; the sound and music fields keep their names."""
    return [
        re.sub(r"^integrated_multimodal_description:", "detailed_description:", text)
        for text in prompts
    ]


def encoded_prompt(sections, body):
    return f"{sections}\n\n{body}" if sections else body


def reference_window_layouts(plan, seconds):
    """All window/beat assignments the context wrapper can sample across stagger phases."""
    if "beat_layouts" in plan:
        return [
            [(index, lo, hi) for index, (lo, hi) in enumerate(layout)]
            for layout in plan["beat_layouts"]
        ], True
    context, prompt = forge_module("context"), forge_module("prompt")
    total, window, overlap = (plan[key] for key in ("latent_t", "window", "overlap"))
    ranges, _ = prompt.segment_ranges(total, len(seconds), segment_weights(seconds, plan["frames"]))
    max_phase = context.max_stagger_phase(window, overlap) if plan["stagger"] else 0
    layouts = [
        [
            (index, lo, hi)
            for index, lo, hi, *_ in context._blended_segment_windows(
                total, window, overlap, ranges, phase, max_phase
            )
        ]
        for phase in range(max_phase + 1)
    ]
    window_audio = (
        len(layouts[0]) == len(seconds)
        and len({index for index, _, _ in layouts[0]}) == len(seconds)
        and all(hi - lo <= window for lo, hi in ranges)
    )
    return layouts, window_audio


def check_anchor(frames, start, length, images, audio, *, last_key=False):
    """The native node silently shortens off-grid images and overhanging sound."""
    if start < 1 or length < 1 or start + length > frames:
        raise ValueError("The approved anchor must fit inside the take.")
    if images is not None and last_key and start + length == frames:
        raise ValueError("The movement overlaps the last frame key.")
    if images is None and audio is None:
        raise ValueError("Connect the approved movement or sound.")
    if images is not None and (
        images.shape[0] != length or (length != 1 and length % FRAMES_PER_CYCLE != 5)
    ):
        raise ValueError("Use one frame or an approved 5 + 17k frame clip without truncation.")
    if audio is not None:
        rate = audio["sample_rate"]
        if rate <= 0 or abs(audio["waveform"].shape[-1] - round(length * rate / FPS)) > 1:
            raise ValueError("Use sound matching the approved anchor duration.")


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
    sections="",
    refpack=None,
    window_selection=None,
    *,
    anchor=None,
    audio_vae=None,
):
    """One encoding per beat, combined into H3Forge's timeline conditioning, then each guide image anchored at its
    pixel frame. Every window sees every guide at its place in the take. With references or shared reference
    sections, the beats are Ref2VA texts: the sections lead each one and the images are prepared once for all.
    With a RefPack set (from MMH3 • References), the prompts are already compiled against it and its cached
    references are used as they are, with no VAE calls. A relay shot is a one-beat take."""
    weights = segment_weights(seconds, frames)
    if refpack is not None:
        from .references import refpack_condition

        positive, latent, _ = refpack_condition(
            text_encoder,
            refpack,
            prompts,
            weights,
            width,
            height,
            frames,
            sections,
            window_selection,
        )
        frame_count = latent["samples"].tensors[0].shape[2]
        if frame_count != video_latent_t(frames):
            raise RuntimeError(
                f"The take was planned for {frames} frames but H3 allocated {frame_count} latents."
            )
    elif sections:
        texts = reference_prompts(prompts)
        if len(texts) == 1:
            positive, latent = MiniMaxH3ReferenceToVideo.execute(
                text_encoder,
                "\n\n".join(t for t in (sections, texts[0]) if t),
                width,
                height,
                frames,
                ref_image_size="match",
                vae=vae,
                ref_images={},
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
                segment_durations=",".join(map(str, weights)),
                delimiter="|",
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
                weights,
            )
        latent, frame_count = _empty_av_latent(width, height, frames)
        if frame_count != frames:
            raise RuntimeError(
                f"The take was planned for {frames} frames but H3 allocated {frame_count}."
            )
    for frame, image in guides:
        positive = MiniMaxH3AddGuide.execute(positive, latent, frame, vae=vae, image=image)[0]
    if anchor is not None:
        start, _, images, audio = anchor
        positive = MiniMaxH3AddGuide.execute(
            positive, latent, start, vae=vae, audio_vae=audio_vae, image=images, audio=audio
        )[0]
    if options.get("offload_text_encoder", False):
        mm.unload_model_and_clones(text_encoder.patcher)
    return positive, latent


def frozen_bounds(plan):
    """Where each earlier window hands over to the next, as a video latent index, from the window plan: the end
    of the earlier window as planned. One cadence earlier, takes with a control network came out as one small
    pattern repeated over the picture after each hand-over (parapet take, 544x960, 23 Nov 2026). The clean takes of
    that test were staggered: on later steps an inner window starts up to a cadence later than planned, so the
    bound then lies a little inside it."""
    if "beat_layouts" in plan:
        return [hi for _, hi in plan["beat_layouts"][0][:-1]]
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
    starts = [lo for lo, _ in plan["beat_layouts"][0]] if "beat_layouts" in plan else plan["starts"]
    for bound, later in zip(bounds, starts[1:], strict=False):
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
        **({"beat_layouts": plan["beat_layouts"]} if "beat_layouts" in plan else {}),
        handoff="lead",
        lead=0.5,
    )[0]


def guidance(model, negatives, options, needed=True):
    """H3Forge's function that gives the NAG node on `model`'s line its negatives, or None when there is nothing
    to guide with: no negative text, a validate-only run, or (unless `needed`) no NAG node on the line.

    H3 samples at CFG 1, where a negative only acts through NAG, so when the negatives are `needed` and NAG is
    off, the run goes ahead and the log says the negatives were not used. Encodes nothing, so it is cheap to call before any file is moved."""
    if not any((text or "").strip() for text in negatives):
        return None
    if model is None or options.get("validate_only"):
        return None
    forge = forge_module("nodes")
    if forge.nag_settings(model) is None:
        # NAG switched off (on H3 Forge Guidance, say) is a choice, not a mistake: the run goes ahead and says so.
        if needed:
            print(
                "[MMH3] A shot has a negative prompt, but NAG is not on the model line into this node, so the "
                "negative has no effect on this run. Turn NAG on in H3 Forge Guidance to use it."
            )
        return None
    return forge.nag_with_negatives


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
