"""Validation for the staged reference manifest shared by podagent and the VAE builder."""

from __future__ import annotations

import json
import math
import re
import runpy
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
MODEL_FAMILY = "minimax-h3"
MAX_SOURCES = 256

# The images copy the app's model table beside these scripts. A checkout uses the same
# resource through model_table.py's normal resolver.
table = runpy.run_path(str(Path(__file__).with_name("model_table.py")))
image_table = Path(__file__).with_name("model-table.json")
H3 = table["row_by_id"](MODEL_FAMILY, table["load"](image_table if image_table.is_file() else None))
BUDGET = H3["reference_assets"]
MAX_NAME = BUDGET["max_name_characters"]
MAX_TRIGGER = BUDGET["max_trigger_characters"]
MAX_DESCRIPTION = BUDGET["max_description_characters"]

SLUG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp"})
VIDEO_SUFFIXES = frozenset({".mp4", ".mov", ".m4v"})
AUDIO_SUFFIXES = frozenset({".wav", ".flac", ".mp3", ".m4a", ".ogg"})

IMAGE_ONLY_ROLES = frozenset({"subject", "character", "item", "outfit", "location", "style"})
VIDEO_ONLY_ROLES = frozenset({"video", "motion"})
REFPACK_ROLES = IMAGE_ONLY_ROLES | VIDEO_ONLY_ROLES | {"reference", "audio"}
AUDIO_CONCEPT_TYPES = frozenset({"voice", "singing", "music_style", "sound_fx", "ambience"})
CONCEPT_TYPES = AUDIO_CONCEPT_TYPES | {
    "generic",
    "identity",
    "pose_motion",
    "clothing",
    "background",
    "style",
}
VIDEO_FRAME_POLICIES = frozenset({"pad final frame", "trim tail"})
SUFFIXES_BY_KIND = {"image": IMAGE_SUFFIXES, "video": VIDEO_SUFFIXES, "audio": AUDIO_SUFFIXES}

MANIFEST_KEYS = frozenset(
    {
        "schema_version",
        "slug",
        "name",
        "trigger",
        "role",
        "concept_type",
        "description",
        "reference_megapixels",
        "video_frame_policy",
        "sources",
    }
)
SOURCE_KEYS = frozenset({"filename", "kind", "original_name"})


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value: Any) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool) and math.isfinite(value)


def _check_basename(name: Any, field: str, allowed_suffixes: frozenset[str]) -> str:
    if (
        not isinstance(name, str)
        or not name
        or name in {".", ".."}
        or any(ch in name for ch in ("/", "\\", "\x00"))
    ):
        raise ValueError(f"{field} must be a flat filename without path separators")
    if Path(name).suffix.lower() not in allowed_suffixes:
        raise ValueError(f"{field} ({name!r}) has an unsupported file extension")
    return name


def validate_manifest(raw: Any, input_dir: Path | None = None) -> dict[str, Any]:
    """Validate and normalize staged ``manifest.json`` (stdlib-only; shared with podagent)."""
    if not isinstance(raw, dict):
        raise ValueError("manifest.json must be a JSON object")
    unknown = set(raw) - MANIFEST_KEYS
    if unknown:
        names = ", ".join(sorted(str(key) for key in unknown))
        raise ValueError(f"manifest.json has unsupported fields: {names}")
    try:
        json.dumps(raw, allow_nan=False)
    except ValueError as exc:
        raise ValueError("manifest.json must contain finite JSON values") from exc

    schema_version = raw.get("schema_version", SCHEMA_VERSION)
    if not _is_int(schema_version) or schema_version != SCHEMA_VERSION:
        raise ValueError(f"schema_version must be {SCHEMA_VERSION}")

    slug = raw.get("slug")
    if not isinstance(slug, str) or not SLUG_RE.fullmatch(slug):
        raise ValueError("slug must match [A-Za-z0-9][A-Za-z0-9._-]{0,63}")
    if slug.lower().endswith(".references"):
        raise ValueError("slug must not end with '.references'")

    name = raw.get("name")
    if not isinstance(name, str) or not name.strip() or "\x00" in name or len(name) > MAX_NAME:
        raise ValueError(f"name must be a non-blank string up to {MAX_NAME} characters")
    name = name.strip()

    trigger = raw.get("trigger")
    if trigger is not None:
        if (
            not isinstance(trigger, str)
            or not trigger.strip()
            or "\x00" in trigger
            or len(trigger.strip()) > MAX_TRIGGER
        ):
            raise ValueError(
                f"trigger must be null or a non-blank string up to {MAX_TRIGGER} characters"
            )
        trigger = trigger.strip()

    role = raw.get("role")
    if not isinstance(role, str) or role not in REFPACK_ROLES:
        raise ValueError(f"role must be one of {', '.join(sorted(REFPACK_ROLES))}")

    concept_type = raw.get("concept_type")
    if not isinstance(concept_type, str) or concept_type not in CONCEPT_TYPES:
        raise ValueError(f"concept_type must be one of {', '.join(sorted(CONCEPT_TYPES))}")

    description = raw.get("description", "")
    if (
        not isinstance(description, str)
        or "\x00" in description
        or len(description) > MAX_DESCRIPTION
    ):
        raise ValueError(f"description must be a string up to {MAX_DESCRIPTION} characters")

    reference_megapixels = raw.get("reference_megapixels", BUDGET["reference_megapixels"])
    if not _is_number(reference_megapixels) or not 0.01 <= float(reference_megapixels) <= 8.0:
        raise ValueError("reference_megapixels must be between 0.01 and 8.0")
    reference_megapixels = float(reference_megapixels)

    video_frame_policy = raw.get("video_frame_policy", "pad final frame")
    if not isinstance(video_frame_policy, str) or video_frame_policy not in VIDEO_FRAME_POLICIES:
        raise ValueError("video_frame_policy must be 'pad final frame' or 'trim tail'")

    raw_sources = raw.get("sources")
    if not isinstance(raw_sources, list) or not 1 <= len(raw_sources) <= MAX_SOURCES:
        raise ValueError(f"sources must contain between 1 and {MAX_SOURCES} entries")

    sources: list[dict[str, Any]] = []
    for index, item in enumerate(raw_sources):
        if not isinstance(item, dict):
            raise ValueError(f"sources[{index}] must be an object")
        extra = set(item) - SOURCE_KEYS
        if extra:
            names = ", ".join(sorted(str(key) for key in extra))
            raise ValueError(f"sources[{index}] has unsupported fields: {names}")
        kind = item.get("kind")
        if not isinstance(kind, str) or kind not in SUFFIXES_BY_KIND:
            raise ValueError(f"sources[{index}].kind must be image, video, or audio")
        filename = _check_basename(
            item.get("filename"), f"sources[{index}].filename", SUFFIXES_BY_KIND[kind]
        )
        original_name = item.get("original_name")
        if original_name is not None:
            if (
                not isinstance(original_name, str)
                or not original_name.strip()
                or "\x00" in original_name
            ):
                raise ValueError(f"sources[{index}].original_name must be a non-blank string")
            original_name = original_name.strip()
        sources.append(
            {
                "filename": filename,
                "kind": kind,
                "original_name": original_name or filename,
            }
        )

    visual_kinds = {src["kind"] for src in sources if src["kind"] != "audio"}
    has_audio = any(src["kind"] == "audio" for src in sources)
    if role in IMAGE_ONLY_ROLES:
        if "video" in visual_kinds:
            raise ValueError(
                f"role {role!r} accepts image sources (plus optional audio), not video"
            )
        if not visual_kinds:
            raise ValueError(f"role {role!r} requires at least one image source")
    elif role in VIDEO_ONLY_ROLES:
        if "image" in visual_kinds:
            raise ValueError(
                f"role {role!r} accepts video sources (plus optional audio), not image"
            )
        if not visual_kinds:
            raise ValueError(f"role {role!r} requires at least one video source")
    elif role == "audio" and (visual_kinds or not has_audio):
        raise ValueError("role 'audio' requires audio sources only")

    if input_dir is not None:
        if not input_dir.is_dir() or input_dir.is_symlink():
            raise ValueError("input directory is missing or invalid")
        for entry in input_dir.iterdir():
            if entry.is_symlink() or not entry.is_file():
                raise ValueError("staged inputs must contain regular flat files only")
            if entry.name.endswith(".part"):
                raise ValueError("wait for every upload to finish")
        for index, src in enumerate(sources):
            path = input_dir / src["filename"]
            if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
                raise ValueError(f"sources[{index}] missing staged file {path.name!r}")

    return {
        "schema_version": SCHEMA_VERSION,
        "slug": slug,
        "name": name,
        "trigger": trigger,
        "role": role,
        "concept_type": concept_type,
        "description": description,
        "reference_megapixels": reference_megapixels,
        "video_frame_policy": video_frame_policy,
        "sources": sources,
    }


if __name__ == "__main__":
    import argparse

    argparse.ArgumentParser(description=__doc__).parse_args()
