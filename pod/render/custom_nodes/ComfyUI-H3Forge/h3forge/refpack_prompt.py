"""Compile RefPack v1 groups into native MiniMax H3 text, vision slots and latents."""

from __future__ import annotations

import json
import re

from .refpack_set import (
    FPS,
    FRAME_STEP,
    MIN_FRAMES,
    check_image_groups,
    h3_latent,
    labels_by_entry,
    reference_layout,
    subject_ids,
)
from .refpack_set import VERSION as VERSION

RAW_SECTIONS = {
    "subject_definitions",
    "summary",
    "retention_analysis",
    "detailed_description",
    "description",
    "overall_soundscape",
    "non_diegetic_music",
}
RAW_HEADER = re.compile(r"^[ \t]*(?:" + "|".join(sorted(RAW_SECTIONS)) + r")[ \t]*:", re.M | re.I)
TAG = re.compile(r"<[^<>]+>")
ROLE_ORDER = {
    "subject": 0,
    "character": 0,
    "item": 0,
    "outfit": 1,
    "location": 2,
    "style": 3,
    "reference": 3,
    "video": 4,
    "motion": 4,
    "audio": 5,
}
TYPED_ROLES = {"character", "item", "motion", "outfit", "location", "style"}

# The H3 text below is part of the pinned RefPack v1 conditioning behavior.
# See the BExplains MIT notice in docs/REFPACKS-NOTICE.md.
DEFINITIONS = {
    "character": "{subject} is one person whose identity, facial features, hairstyle and body proportions are shown in {media}. These pictures show the same person.",
    "subject": "{subject} is one subject shown in {media}. These pictures show the same subject; preserve its defining visual features.",
    "item": "{subject} is one object shown in {media}. These pictures show the same item; preserve its shape, proportions, colors, materials and distinctive details.",
    "outfit": "{media} supplies the same outfit reference; it does not define an additional person.",
    "location": "{media} defines the same location, environment and architecture.",
    "style": "{media} supplies the visual style reference; use its aesthetic, colors, lighting and rendering style as requested, without defining an additional subject.",
    "video": "{media} supplies the source performance, movement and temporal structure.",
    "motion": "{media} supplies the requested motion, poses, movement and temporal structure for the target subject.",
    "audio": "{media} supplies an audio reference; use it as requested in the shot instruction.",
}
RETENTION = {
    "item": "preserve object identity, shape, proportions, colors, materials and distinctive details.",
    "character": "preserve identity, face, hair and body proportions; apply an explicitly referenced outfit where requested.",
    "subject": "preserve defining visual features; apply an explicitly referenced outfit where requested.",
}


def reference_window(references: dict, output_frames: int, compress_motion: bool = False) -> dict:
    if compress_motion:
        return references
    if output_frames < MIN_FRAMES or output_frames % FRAME_STEP != MIN_FRAMES:
        raise ValueError("Reference window requires an H3-aligned output frame count.")
    return {
        **references,
        "groups": [
            {
                **group,
                "entries": [
                    leading_video(entry, output_frames) if entry["kind"] == "video" else entry
                    for entry in group["entries"]
                ],
            }
            for group in references["groups"]
        ],
    }


def leading_video(entry: dict, output_frames: int) -> dict:
    latent = h3_latent(entry["latent"], "video")
    time = latent.shape[2]
    if time < 2 or (time - 2) % 5:
        raise ValueError("Reference video does not have a native H3 temporal grid.")
    encoded_frames = (time - 2) // 5 * FRAME_STEP + MIN_FRAMES
    source_frames = int(entry.get("frame_count", encoded_frames))
    if source_frames != encoded_frames:
        raise ValueError("Reference frame count and H3 latent timeline disagree.")
    if source_frames <= output_frames:
        return entry
    timestamps = entry["timestamps"]
    indices = [i for i, t in enumerate(timestamps) if float(t) < output_frames / FPS]
    if not indices:
        raise ValueError(
            "Reference video has no vision frames inside the requested leading window."
        )
    latent_t = 2 + (output_frames - MIN_FRAMES) // FRAME_STEP * 5
    return {
        **entry,
        "latent": latent[:, :, :latent_t].contiguous(),
        "vision": entry["vision"][indices].contiguous(),
        "timestamps": [timestamps[i] for i in indices],
        "source_frame_count": source_frames,
        "frame_count": output_frames,
    }


def payload(entry: dict) -> tuple[dict, dict]:
    kind = entry["kind"]
    if kind == "audio":
        audio = h3_latent(entry["audio_latent"], kind)
        return {"kind": kind, "ref_audio_t": audio.shape[-1], "audio_latent": audio}, {"type": kind}
    latent = h3_latent(entry["latent"], kind)
    block = {
        "kind": kind,
        "latent_h": latent.shape[-2],
        "latent_w": latent.shape[-1],
        "latent": latent,
    }
    item = {"type": kind, "data": entry["vision"]}
    if kind == "video":
        block.update(latent_t=latent.shape[2], ref_audio_t=0, audio_latent=None)
        item["timestamps"] = list(entry["timestamps"])
    return block, item


def is_raw(prompt: str) -> bool:
    if RAW_HEADER.search(prompt):
        return True
    try:
        value = json.loads(prompt)
    except ValueError:
        return False
    return isinstance(value, dict) and bool(RAW_SECTIONS.intersection(value))


def compile_text(
    groups: list[dict],
    media: dict[int, dict[int, str]],
    prompt: str,
    auto_outfit: bool,
    allow_raw_prompt: bool,
    task: str,
) -> tuple[str, str]:
    subjects = subject_ids(groups)
    ordered = sorted(
        enumerate(groups),
        key=lambda pair: (ROLE_ORDER[pair[1]["role"]], subjects.get(pair[0], pair[1]["role_id"])),
    )
    report = []
    definitions = []
    native: dict[str, str] = {}
    aliases: dict[str, str] = {}
    outfits = {}
    for index, group in ordered:
        role, role_id, name = group["role"], group["role_id"], group["name"]
        labels = [media[index][entry] for entry in range(len(group["entries"]))]
        joined = " and ".join(labels)
        subject = f"<Subject {subjects[index]}>" if index in subjects else ""
        role_tag = f"<{role.title()} {role_id}>"
        for label in labels:
            native[label] = label
        if subject:
            native[subject] = subject
        if role in TYPED_ROLES:
            replacement = subject or joined
            native[role_tag] = (
                "the location shown in " + joined if role == "location" else replacement
            )
            head = f"{role_tag} -> {subject}" if subject else role_tag
        else:
            head = f"{role} {role_id}"
        if role == "outfit":
            outfits[role_tag] = joined
        if alias := group.get("alias"):
            named_media = (
                native[role_tag] if role in TYPED_ROLES else " and ".join(media[index].values())
            )
            aliases[f"<{alias}>"] = subject or named_media
        report.append(f"{head}: {name} -> {', '.join(labels)}")
        if role in DEFINITIONS:
            items = labels if role in {"motion", "video", "audio"} else [joined]
            definitions.extend(
                DEFINITIONS[role].format(subject=subject, media=item) for item in items
            )
    if not prompt.strip():
        raise ValueError("Enter a shot prompt.")
    if is_raw(prompt):
        if not allow_raw_prompt:
            raise ValueError(
                "Structured H3 prompt detected. Enable Allow Raw Prompt to pass it through unchanged, or enter a shot instruction."
            )
        return prompt, "\n".join(report)

    replacements = {tag.casefold(): value for tag, value in (native | aliases).items()}
    # Resolve named aliases before checking explicit outfit use, as in the original compiler.
    outfit_tags = {tag.casefold() for tag in outfits}
    outfit_pictures = {
        label.casefold() for value in outfits.values() for label in TAG.findall(value)
    }
    outfit_names = {
        f"<{g['alias']}>".casefold() for g in groups if g["role"] == "outfit" and g.get("alias")
    }
    used = {tag.casefold() for tag in TAG.findall(prompt)}
    explicit = bool(used & (outfit_tags | outfit_pictures | outfit_names | {"<picture n>"}))
    if len(outfits) == 1:
        replacements["<picture n>"] = next(iter(outfits.values()))

    def resolve(match):
        tag = match.group()
        if tag.casefold() not in replacements:
            raise ValueError(
                f"Prompt refers to missing {tag}. Check the reference map or alias spelling."
            )
        # <Picture N> in the pinned grammar is only rewritten with a single outfit.
        return replacements[tag.casefold()]

    text = TAG.sub(resolve, prompt.strip())
    wearers = [number for index, number in subjects.items() if groups[index]["role"] != "item"]
    if auto_outfit and len(outfits) == len(wearers) == 1 and not explicit:
        outfit = next(iter(outfits.values()))
        if len(wearers) < len(subjects):
            text = text.rstrip() + f" <Subject {wearers[0]}> is wearing the outfit in {outfit}."
        else:
            text = text.rstrip(" .") + f", wearing the outfit in {outfit}."
    if aliases:
        report = [
            f"Included: <{g['alias']}> ({g['name']})"
            if g.get("alias")
            else f"Included: {g['name']}"
            for g in groups
        ] + report
    if task == "h3_image":
        compiled = "subject_definitions:\n" + "\n".join(definitions) + "\n\ndescription:\n" + text
        return compiled, "\n".join(report)

    roles = {number: groups[index]["role"] for index, number in subjects.items()}
    retention = "\n".join(
        f"<Subject {number}>: {RETENTION[role]}" for number, role in sorted(roles.items())
    )
    sound, music = ("No dialogue.", "No music is requested.")
    if any(
        group["role"] == "audio" or any(e["kind"] == "audio" for e in group["entries"])
        for group in groups
    ):
        sound = "Follow the shot instruction for referenced audio, speech and music."
        music = "Use referenced music only as requested in the shot instruction."
    sections = {
        "subject_definitions": "\n".join(definitions),
        "summary": text,
        "retention_analysis": retention or "Preserve the explicitly referenced visual content.",
        "detailed_description": text,
        "overall_soundscape": sound,
        "non_diegetic_music": music,
    }
    return "\n\n".join(f"{key}:\n{value}" for key, value in sections.items()), "\n".join(report)


def prepare_media(layout):
    """Validate and package each latent once, regardless of the number of beats."""
    blocks, items = [], []
    for _, _, entry, _ in layout:
        block, item = payload(entry)
        blocks.append(block)
        items.append(item)
    return blocks, items


def assemble(references: dict, prompt: str, task: str, auto_outfit=True, allow_raw_prompt=False):
    if task not in ("h3_video", "h3_image"):
        raise ValueError("Select H3 Image or H3 Ref2VA for this RefPack.")
    if task == "h3_image":
        check_image_groups(references)
    layout = list(reference_layout(references))
    blocks, items = prepare_media(layout)
    text, report = compile_text(
        references["groups"], labels_by_entry(layout), prompt, auto_outfit, allow_raw_prompt, task
    )
    return text, blocks, items, report
