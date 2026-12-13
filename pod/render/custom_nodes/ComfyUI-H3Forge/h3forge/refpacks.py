# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
"""Condition an H3 image or independent video beats on a pre-encoded RefPack set."""

from __future__ import annotations

from typing import Any

import torch

from . import refpack_prompt, refpack_set, refpack_windows
from .prompt import (
    DEFAULT_SEGMENT_DELIMITER,
    combine_conditioning_segments,
    compose_segment_prompts,
    parse_segment_durations,
    split_pipe_prompt,
)

CANVAS_MULTIPLE = 32
validate_h3_references = refpack_set.check_groups


def _check_canvas(width, height):
    if any(not isinstance(n, int) or n < 64 or n % CANVAS_MULTIPLE for n in (width, height)):
        raise ValueError(
            f"H3 output width and height must be multiples of {CANVAS_MULTIPLE} (at least 64)."
        )


def _condition(clip, tokens, blocks):
    cond = clip.encode_from_tokens_scheduled(tokens)
    if not cond or any("minimax_token_tags" not in c[1] for c in cond):
        raise ValueError(
            "CLIP did not produce native H3 token tags. Load the H3 Qwen3-VL encoder with CLIPLoader type minimax."
        )
    return [[c, {**meta, "minimax_refs": list(blocks)}] for c, meta in cond]


def encode_refpack_image(
    clip,
    references: dict,
    prompt: str,
    width: int,
    height: int,
    *,
    auto_outfit: bool = True,
    allow_raw_prompt: bool = False,
):
    """Match MiniMaxH3ImageConditioning using the set's existing vision pixels and latents."""
    _check_canvas(width, height)
    compiled, blocks, items, report = refpack_prompt.assemble(
        references, prompt, "h3_image", auto_outfit, allow_raw_prompt
    )
    # H3 Image labels vision slots "Picture 1: " while the prompt uses "<Picture 1>".
    tokens = clip.tokenize(
        compiled, images=[item["data"] for item in items], picture_label="Picture %d: "
    )
    positive = _condition(clip, tokens, blocks)
    for _, metadata in positive:
        metadata["bexplains_refpacks"] = {
            "version": refpack_prompt.VERSION,
            "reference_map": report,
            "prompt": compiled,
        }

    from comfy.model_management import intermediate_device

    samples = torch.zeros([1, 24, 1, height // 16, width // 16], device=intermediate_device())
    return positive, {"samples": samples}, report


def scoped_text(compiled, dropped):
    """Remove glossary/summary entries that would name unavailable reference slots."""
    if not dropped:
        return compiled
    lines = []
    shared = False
    for line in compiled.splitlines():
        header = refpack_prompt.RAW_HEADER.match(line)
        if header:
            shared = header.group().split(":")[0].strip().lower() in {
                "subject_definitions",
                "summary",
                "retention_analysis",
            }
        if shared and refpack_windows.tags(line) & dropped:
            if header:
                lines.append(header.group().rstrip())
        else:
            lines.append(line)
    return "\n".join(lines)


def tokenize_selected(clip, text, items, labels, keep):
    """Use native vision slots and timestamps with their original take-wide labels."""

    def entries(value):
        (key,) = value
        (batch,) = value[key]
        if key != encoder:
            raise ValueError("RefPack windows require one MiniMax H3 tokenizer stream.")
        return batch

    tokens = clip.tokenize(text)
    (encoder,) = tokens
    result = []
    for index in keep:
        item = items[index]
        native_label = refpack_set.MEDIA_LABELS[item["type"]]
        prefix = entries(clip.tokenize(f"<{native_label} 1>: "))
        slot = entries(clip.tokenize("", minimax_ref_items=[item]))
        if slot[: len(prefix)] != prefix:
            raise ValueError(
                "The MiniMax H3 tokenizer did not emit the expected RefPack slot label."
            )
        result.extend(entries(clip.tokenize(f"{labels[index]}: ")))
        result.extend(slot[len(prefix) :])
    result.extend(entries(tokens))
    return {encoder: [result]}


def encode_refpack_pipe_prompt(
    clip,
    references: dict,
    prompt: str,
    width: int,
    height: int,
    length: int,
    *,
    global_prompt: str = "",
    segment_durations: str = "",
    delimiter: str = DEFAULT_SEGMENT_DELIMITER,
    auto_outfit: bool = True,
    compress_motion: bool = False,
    allow_raw_prompt: bool = False,
    h3_core: Any = None,
    empty_av_latent=None,
    window_selection=None,
):
    """Compile a multi-beat H3Forge timeline against one shared pre-encoded RefPack set.

    Zero VAE encode calls occur. Returns (positive_conditioning, av_latent, reference_map).
    """
    _check_canvas(width, height)
    if not isinstance(length, int) or isinstance(length, bool) or length < 5:
        raise ValueError("H3 video length must be an integer >= 5 frames.")

    validate_h3_references(references)
    core = refpack_prompt if h3_core is None else h3_core

    texts = split_pipe_prompt(prompt, delimiter)
    durations = parse_segment_durations(segment_durations, len(texts))
    # Compose global_prompt before core.assemble so allow_raw_prompt=True sees
    # global_prompt + beat as one structured H3 prompt and preserves soundscape/music.
    texts = compose_segment_prompts(texts, global_prompt)

    if empty_av_latent is None:
        from comfy_extras.nodes_minimax_h3 import _empty_av_latent as empty_av_latent
    latent, actual_length = empty_av_latent(width, height, length)
    windowed = core.reference_window(references, actual_length, compress_motion)
    if window_selection is not None and len(window_selection) != len(texts):
        raise ValueError("RefPack window selection must have one entry per prompt.")
    labels = (
        [label for _, _, _, label in refpack_set.reference_layout(windowed)]
        if window_selection
        else []
    )

    compiled_texts: list[str] = []
    shared_blocks = None
    shared_items = None
    mapping = ""
    for text in texts:
        compiled, blocks, items, report = core.assemble(
            windowed,
            text,
            "h3_video",
            auto_outfit=auto_outfit,
            allow_raw_prompt=allow_raw_prompt,
        )
        compiled_texts.append(compiled)
        if shared_blocks is None:
            shared_blocks = list(blocks)
            shared_items = items
            mapping = report

    conditionings = []
    packed_selection = None
    if window_selection is not None and any(
        len(keep) < len(labels) for keep, _ in window_selection
    ):
        packed_selection = (len(labels), tuple(keep for keep, _ in window_selection))
    for index, compiled in enumerate(compiled_texts):
        # Each compiled entry came from an assembled beat above.
        assert shared_items is not None and shared_blocks is not None
        # Copy the outer list, per-item dicts, and timestamp lists per beat so an in-place
        # tokenizer cannot corrupt shared_items for later beats while keeping tensor identity.
        beat_items = [
            {**item, "timestamps": list(item["timestamps"])} if "timestamps" in item else dict(item)
            for item in shared_items
        ]
        keep, dropped = window_selection[index] if window_selection is not None else (None, set())
        if keep is not None and len(keep) < len(beat_items):
            compiled = scoped_text(compiled, dropped)
            compiled_texts[index] = compiled
            tokens = tokenize_selected(clip, compiled, beat_items, labels, keep)
        else:
            tokens = clip.tokenize(compiled, minimax_ref_items=beat_items)
        # Keep per-beat metadata keys strictly uniform for combine_conditioning_segments.
        conditionings.append(_condition(clip, tokens, shared_blocks))

    combined = combine_conditioning_segments(
        conditionings, durations, refpack_selection=packed_selection
    )
    # Attach BExplains audit payload on the combined primary entry after segment verification.
    combined[0][1]["bexplains_refpacks"] = {
        "version": core.VERSION,
        "reference_map": mapping,
        "prompt": compiled_texts[0],
        "prompts": tuple(compiled_texts),
    }

    policy_line = (
        "Reference policy: Compress Motion — complete source clips"
        if compress_motion
        else "Reference policy: native leading window, capped at output length"
    )
    video_lines = [
        f"{group['name']}: {entry.get('source_frame_count', entry.get('frame_count', 'unknown'))} "
        f"source frames -> {entry.get('frame_count', 'unknown')} reference frames used"
        for group in windowed["groups"]
        for entry in group["entries"]
        if entry.get("kind") == "video"
    ]
    report_lines = [mapping, policy_line, *video_lines]
    details = (
        "\n".join(report_lines)
        + f"\nsegments: {len(compiled_texts)}\n"
        + f"output frames: {actual_length} ({actual_length / 24.0:.3f}s at 24 fps)\n"
        + f"canvas: {width}x{height}"
    )
    return combined, latent, details
