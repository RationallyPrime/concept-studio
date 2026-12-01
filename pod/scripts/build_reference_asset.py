#!/usr/bin/env python3
"""Build MiniMax H3 RefPack (v1) and RefMod (v5) reference assets from staged media.

    build_reference_asset.py --run RUN_DIR   # the build-reference-asset service (GPU)

Stdlib-only at import time so ``python -I build_reference_asset.py --help`` succeeds without
torch, safetensors, Pillow, or ai-toolkit installed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import runpy
import subprocess
import sys
import tempfile
import wave
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
MODEL_FAMILY = "minimax-h3"
PARAMS_FILE = "reference-asset.json"
MANIFEST_FILE = "manifest.json"
INPUT_DIR = "inputs"
OUTPUT_DIR = "output"

REFPACK_META_KEY = "bexplains_refpack"
REFPACK_FORMAT = "bexplains.refpack"
REFPACK_VERSION = 1

REFMOD_META_KEY = "refmod_meta"
REFMOD_FORMAT = "minimax_h3_refmod"
REFMOD_BUNDLE_VERSION = 5
REFMOD_MEMBER_VERSION = 4

SLUG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp"})
VIDEO_SUFFIXES = frozenset({".mp4", ".mov", ".m4v"})
AUDIO_SUFFIXES = frozenset({".wav", ".flac", ".mp3", ".m4a", ".ogg"})

REFPACK_ROLES = frozenset(
    {
        "subject",
        "character",
        "item",
        "video",
        "motion",
        "outfit",
        "location",
        "reference",
        "audio",
        "style",
    }
)
IMAGE_ONLY_ROLES = frozenset({"subject", "character", "item", "outfit", "location", "style"})
VIDEO_ONLY_ROLES = frozenset({"video", "motion"})
CONCEPT_TYPES = frozenset(
    {
        "generic",
        "identity",
        "pose_motion",
        "clothing",
        "background",
        "voice",
        "singing",
        "music_style",
        "sound_fx",
        "ambience",
        "style",
    }
)
AUDIO_CONCEPT_TYPES = frozenset({"voice", "singing", "music_style", "sound_fx", "ambience"})
ALLOWED_FORMATS = frozenset({"refpack", "refmod"})
VIDEO_FRAME_POLICIES = frozenset({"pad final frame", "trim tail"})
BUDGET_POLICIES = frozenset({"error", "truncate"})
SOURCE_KINDS = frozenset({"image", "video", "audio"})

MANIFEST_KEYS = frozenset(
    {
        "schema_version",
        "slug",
        "name",
        "trigger",
        "role",
        "concept_type",
        "description",
        "formats",
        "reference_megapixels",
        "refmod_resolution",
        "refmod_max_tokens",
        "refmod_budget_policy",
        "refmod_background_retention",
        "video_frame_policy",
        "sources",
    }
)
SOURCE_KEYS = frozenset({"filename", "kind", "mask_filename", "original_name"})

MIN_VAE_EDGE = 320
REFPACK_SHORT_EDGE_CAP = 2048
TARGET_VIDEO_FPS = 24.0
AUDIO_SAMPLE_RATE = 32000
AUDIO_HOP_LENGTH = 800
AUDIO_CHUNK_SECONDS = 10.0
AUDIO_MAX_SECONDS_REFMOD = 30.0
REFPACK_HEAVY_TOKEN_WARNING = 5120
MAX_SOURCES = 256

EXIT_FAILED = 1
EXIT_BAD_INPUT = 2


def say(message: str) -> None:
    print(f"[refasset] {message}", flush=True)


def aitoolkit_directory() -> str:
    return os.environ.get("AI_TOOLKIT_DIR", "/opt/ai-toolkit")


def _h3_recipe() -> dict[str, Any]:
    return runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))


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
    if not isinstance(name, str) or not name.strip() or "\x00" in name or len(name) > 200:
        raise ValueError("name must be a non-blank string up to 200 characters")
    name = name.strip()

    trigger = raw.get("trigger")
    if trigger is not None:
        if (
            not isinstance(trigger, str)
            or not trigger.strip()
            or "\x00" in trigger
            or len(trigger.strip()) > 128
        ):
            raise ValueError("trigger must be null or a non-blank string up to 128 characters")
        trigger = trigger.strip()

    role = raw.get("role")
    if role not in REFPACK_ROLES:
        raise ValueError(f"role must be one of {', '.join(sorted(REFPACK_ROLES))}")

    concept_type = raw.get("concept_type")
    if concept_type not in CONCEPT_TYPES:
        raise ValueError(f"concept_type must be one of {', '.join(sorted(CONCEPT_TYPES))}")

    description = raw.get("description", "")
    if not isinstance(description, str) or "\x00" in description or len(description) > 4000:
        raise ValueError("description must be a string up to 4000 characters")

    formats_raw = raw.get("formats", ["refpack", "refmod"])
    if (
        not isinstance(formats_raw, list)
        or not formats_raw
        or any(not isinstance(item, str) or item not in ALLOWED_FORMATS for item in formats_raw)
        or len(set(formats_raw)) != len(formats_raw)
    ):
        raise ValueError("formats must be a non-empty list of unique values from refpack, refmod")
    formats = list(formats_raw)

    reference_megapixels = raw.get("reference_megapixels", 0.3)
    if not _is_number(reference_megapixels) or not 0.01 <= float(reference_megapixels) <= 8.0:
        raise ValueError("reference_megapixels must be between 0.01 and 8.0")
    reference_megapixels = float(reference_megapixels)

    refmod_resolution = raw.get("refmod_resolution", 1024)
    if not _is_int(refmod_resolution) or not MIN_VAE_EDGE <= refmod_resolution <= 2048:
        raise ValueError("refmod_resolution must be an integer between 320 and 2048")

    refmod_max_tokens = raw.get("refmod_max_tokens", 5120)
    if not _is_int(refmod_max_tokens) or refmod_max_tokens < 0:
        raise ValueError("refmod_max_tokens must be a non-negative integer")

    refmod_budget_policy = raw.get("refmod_budget_policy", "error")
    if refmod_budget_policy not in BUDGET_POLICIES:
        raise ValueError("refmod_budget_policy must be 'error' or 'truncate'")

    refmod_bg = raw.get("refmod_background_retention", 0.0)
    if not _is_number(refmod_bg) or not 0.0 <= float(refmod_bg) <= 1.0:
        raise ValueError("refmod_background_retention must be between 0.0 and 1.0")
    refmod_bg = float(refmod_bg)

    video_frame_policy = raw.get("video_frame_policy", "pad final frame")
    if video_frame_policy not in VIDEO_FRAME_POLICIES:
        raise ValueError("video_frame_policy must be 'pad final frame' or 'trim tail'")

    raw_sources = raw.get("sources")
    if not isinstance(raw_sources, list) or not 1 <= len(raw_sources) <= MAX_SOURCES:
        raise ValueError(f"sources must contain between 1 and {MAX_SOURCES} entries")

    sources: list[dict[str, Any]] = []
    suffixes_by_kind = {
        "image": IMAGE_SUFFIXES,
        "video": VIDEO_SUFFIXES,
        "audio": AUDIO_SUFFIXES,
    }
    for index, item in enumerate(raw_sources):
        if not isinstance(item, dict):
            raise ValueError(f"sources[{index}] must be an object")
        extra = set(item) - SOURCE_KEYS
        if extra:
            names = ", ".join(sorted(str(key) for key in extra))
            raise ValueError(f"sources[{index}] has unsupported fields: {names}")
        kind = item.get("kind")
        if not isinstance(kind, str) or kind not in SOURCE_KINDS:
            raise ValueError(f"sources[{index}].kind must be image, video, or audio")
        filename = _check_basename(
            item.get("filename"), f"sources[{index}].filename", suffixes_by_kind[kind]
        )
        mask_filename = item.get("mask_filename")
        if mask_filename is not None:
            if kind == "audio":
                raise ValueError(f"sources[{index}].mask_filename is not supported for audio")
            mask_filename = _check_basename(
                mask_filename, f"sources[{index}].mask_filename", IMAGE_SUFFIXES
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
                "mask_filename": mask_filename,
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
            media_path = input_dir / src["filename"]
            if (
                media_path.is_symlink()
                or not media_path.is_file()
                or media_path.stat().st_size == 0
            ):
                raise ValueError(f"sources[{index}] missing staged file {src['filename']!r}")
            mask = src["mask_filename"]
            if mask is not None:
                mask_path = input_dir / mask
                if (
                    mask_path.is_symlink()
                    or not mask_path.is_file()
                    or mask_path.stat().st_size == 0
                ):
                    raise ValueError(f"sources[{index}] missing staged mask {mask!r}")

    return {
        "schema_version": SCHEMA_VERSION,
        "slug": slug,
        "name": name,
        "trigger": trigger,
        "role": role,
        "concept_type": concept_type,
        "description": description,
        "formats": formats,
        "reference_megapixels": reference_megapixels,
        "refmod_resolution": refmod_resolution,
        "refmod_max_tokens": refmod_max_tokens,
        "refmod_budget_policy": refmod_budget_policy,
        "refmod_background_retention": refmod_bg,
        "video_frame_policy": video_frame_policy,
        "sources": sources,
    }


def _sha256_file(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def _atomic_write_bytes(destination: Path, data: bytes) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".refasset-", suffix=".tmp", dir=destination.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp_name, destination)
    finally:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)


def _atomic_save_safetensors(
    tensors: dict[str, Any], metadata: dict[str, str], destination: Path
) -> None:
    from safetensors.torch import save_file

    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".refasset-", suffix=".tmp", dir=destination.parent)
    os.close(fd)
    try:
        save_file(tensors, tmp_name, metadata=metadata)
        os.replace(tmp_name, destination)
    finally:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)


# --- geometry, sampling, and latent math (parity with ComfyUI-MiniMax-H3-RefPacks & H3Mod) ---


def resize_area_dims(
    width: int, height: int, megapixels: float, short_edge: int | None = None
) -> tuple[int, int]:
    if width <= 0 or height <= 0:
        raise ValueError(f"invalid source dimensions {width}x{height}")
    scale = min(1.0, math.sqrt(megapixels * 1_000_000.0 / (width * height)))
    if short_edge is not None:
        scale = min(scale, short_edge / min(width, height))
    tw = max(32, round(width * scale / 32) * 32)
    th = max(32, round(height * scale / 32) * 32)
    return tw, th


def resize_ref_dims(width: int, height: int, short_edge: int) -> tuple[int, int]:
    if width <= 0 or height <= 0:
        raise ValueError(f"invalid source dimensions {width}x{height}")
    scale = min(1.0, short_edge / min(width, height))
    tw = max(32, round(width * scale / 32) * 32)
    th = max(32, round(height * scale / 32) * 32)
    return tw, th


def ensure_min_size_dims(width: int, height: int, floor: int = MIN_VAE_EDGE) -> tuple[int, int]:
    if width >= floor and height >= floor:
        return width, height
    scale = floor / min(width, height)
    tw = max(floor, round(width * scale / 32) * 32)
    th = max(floor, round(height * scale / 32) * 32)
    return tw, th


def _tensor_u8_bytes(tensor: Any) -> bytes:
    raw = tensor.contiguous()
    try:
        return raw.numpy().tobytes()
    except RuntimeError:
        return bytes(raw.view(-1).tolist())


def _lanczos_resize_bhwc(frames: Any, target_w: int, target_h: int) -> Any:
    import torch
    from PIL import Image

    rgb = frames[..., :3].detach().cpu().float().clamp(0.0, 1.0)
    if rgb.shape[1] == target_h and rgb.shape[2] == target_w:
        return rgb.contiguous()
    resized = []
    for i in range(rgb.shape[0]):
        raw_u8 = (rgb[i] * 255.0).round().clamp(0.0, 255.0).to(torch.uint8)
        img = Image.frombytes(
            "RGB", (int(rgb.shape[2]), int(rgb.shape[1])), _tensor_u8_bytes(raw_u8)
        )
        img = img.resize((target_w, target_h), Image.Resampling.LANCZOS)
        arr = torch.frombuffer(bytearray(img.tobytes()), dtype=torch.uint8).reshape(
            target_h, target_w, 3
        )
        resized.append(arr.float() / 255.0)
    return torch.stack(resized, dim=0).clamp(0.0, 1.0).contiguous()


def ensure_min_size(frames: Any, floor: int = MIN_VAE_EDGE) -> Any:
    h, w = int(frames.shape[1]), int(frames.shape[2])
    tw, th = ensure_min_size_dims(w, h, floor=floor)
    return _lanczos_resize_bhwc(frames, tw, th)


def refpack_dims(
    width: int, height: int, megapixels: float, *, short_edge: int | None = REFPACK_SHORT_EDGE_CAP
) -> tuple[int, int]:
    return ensure_min_size_dims(*resize_area_dims(width, height, megapixels, short_edge=short_edge))


def refmod_dims(width: int, height: int, short_edge: int) -> tuple[int, int]:
    return ensure_min_size_dims(*resize_ref_dims(width, height, short_edge=short_edge))


def resize_for_refpack(
    frames: Any,
    megapixels: float,
    *,
    short_edge: int | None = REFPACK_SHORT_EDGE_CAP,
    source_size: tuple[int, int] | None = None,
) -> Any:
    """Resizes to the RefPack size of `source_size` (width, height), or of the frames themselves.

    A video decoded at a reduced working size passes its source size, so the output size, and the
    token count, stay exactly what the source would give.
    """
    w, h = source_size or (int(frames.shape[2]), int(frames.shape[1]))
    tw, th = refpack_dims(w, h, megapixels, short_edge=short_edge)
    return _lanczos_resize_bhwc(frames, tw, th)


def resize_for_refmod(
    frames: Any, short_edge: int, *, source_size: tuple[int, int] | None = None
) -> Any:
    w, h = source_size or (int(frames.shape[2]), int(frames.shape[1]))
    tw, th = refmod_dims(w, h, short_edge)
    return _lanczos_resize_bhwc(frames, tw, th)


def video_decode_size(width: int, height: int, targets: list[tuple[int, int]]) -> tuple[int, int]:
    """The smallest aspect-preserving decode size no smaller than any target, never above the source.

    Decoding at this size keeps memory proportional to the reference resolution rather than the
    source clip's, while every later resize remains a downscale to the exact target.
    """
    scale = min(1.0, max(max(tw / width, th / height) for tw, th in targets))
    return min(width, math.ceil(width * scale)), min(height, math.ceil(height * scale))


def resample_video_refpack(frames: Any, fps: float, frame_policy: str) -> tuple[Any, int]:
    import torch

    if frames.shape[0] < 2:
        raise ValueError("video reference must contain at least 2 frames")
    if not math.isfinite(fps) or fps <= 0:
        raise ValueError(f"video has invalid fps: {fps}")
    n = max(5, round(int(frames.shape[0]) * TARGET_VIDEO_FPS / fps))
    idx = (
        (torch.arange(n, device=frames.device) * fps / TARGET_VIDEO_FPS)
        .floor()
        .long()
        .clamp(max=int(frames.shape[0]) - 1)
    )
    sampled = frames[idx]
    original = n
    if frame_policy == "pad final frame":
        while n % 17 != 5:
            n += 1
        if n > sampled.shape[0]:
            pad = sampled[-1:].expand(n - int(sampled.shape[0]), -1, -1, -1)
            sampled = torch.cat([sampled, pad], dim=0)
    else:
        while n % 17 != 5:
            n -= 1
        sampled = sampled[:n]
    return sampled.contiguous(), original


def snap_to_causal_grid(n_frames: int) -> int:
    if n_frames < 1:
        raise ValueError("video reference must contain at least 1 frame")
    if n_frames < 5:
        return 1
    return ((n_frames - 5) // 17) * 17 + 5


def sample_video_for_refmod(frames: Any) -> Any:
    import torch

    count = snap_to_causal_grid(int(frames.shape[0]))
    if count == int(frames.shape[0]):
        return frames
    idx = torch.linspace(0, int(frames.shape[0]) - 1, count, device=frames.device).round().long()
    return frames[idx].contiguous()


def blur_latent(z: Any, factor: int = 8) -> Any:
    """On-manifold 8x spatial low-pass matching ComfyUI-MiniMaxH3Mod/core.py:_blur_latent."""
    import torch.nn.functional as F

    if z.device.type == "mps":
        return blur_latent(z.cpu(), factor).to(z.device)
    if z.dim() == 4:
        b, c, stereo, t = z.shape
        if t <= 1:
            return z
        flat = z.reshape(b * c * stereo, 1, t).float()
        down = F.adaptive_avg_pool1d(flat, max(1, t // factor))
        return (
            F.interpolate(down, size=t, mode="linear", align_corners=False)
            .reshape_as(z)
            .to(z.dtype)
        )
    if z.dim() != 5:
        raise ValueError(f"unsupported RefMod latent shape: {tuple(z.shape)}")
    t, h, w = z.shape[2], z.shape[3], z.shape[4]
    sh, sw = max(1, h // factor), max(1, w // factor)
    down = F.adaptive_avg_pool3d(z.float(), (t, sh, sw))
    up = F.interpolate(down, size=(t, h, w), mode="trilinear", align_corners=False)
    return up.to(z.dtype)


def resize_mask_to_pixels(mask: Any, target_h: int, target_w: int) -> Any:
    """Bilinearly align [N, H_m, W_m] float32 mask (1.0=keep, 0.0=suppress) to pixel shape."""
    import torch.nn.functional as F

    m = mask.float().clamp(0.0, 1.0)
    if m.ndim == 2:
        m = m.unsqueeze(0)
    if m.shape[1] == target_h and m.shape[2] == target_w:
        return m.contiguous()
    resized = F.interpolate(
        m.unsqueeze(1), size=(target_h, target_w), mode="bilinear", align_corners=False
    )
    return resized.squeeze(1).clamp(0.0, 1.0).contiguous()


def mask_latent(z: Any, mask_px: Any, background_retention: float = 0.0) -> Any:
    """Exact ComfyUI-MiniMaxH3Mod _mask_latent: 1.0=keep, 0.0=suppress (zero inversion)."""
    import torch
    import torch.nn.functional as F

    t, h_lat, w_lat = int(z.shape[2]), int(z.shape[3]), int(z.shape[4])
    mp = mask_px.unsqueeze(1)
    if mp.shape[0] == 1 and t > 1:
        mp = mp.expand(t, -1, -1, -1)
    elif mp.shape[0] != t:
        idx = torch.linspace(0, int(mp.shape[0]) - 1, t).round().long()
        mp = mp[idx]
    mp = F.adaptive_avg_pool2d(mp.float(), (h_lat, w_lat))
    mp = mp.permute(1, 0, 2, 3).unsqueeze(0).clamp(0.0, 1.0).to(z.device)
    weight = background_retention + (1.0 - background_retention) * mp
    blurred = blur_latent(z, factor=8)
    return (weight * z.float() + (1.0 - weight) * blurred).to(z.dtype)


def dedup_frame_indices(z: Any, threshold: float = 0.02) -> list[int]:
    t = int(z.shape[2])
    if t <= 1:
        return list(range(t))
    flat = z[0].float()
    kept = [0]
    prev = flat[:, 0]
    for i in range(1, t):
        cur = flat[:, i]
        denom = (cur.abs().mean() + prev.abs().mean()) / 2 + 1e-6
        diff = (cur - prev).abs().mean() / denom
        if float(diff) >= threshold:
            kept.append(i)
            prev = cur
    return kept


def fit_video_token_budget(latent: Any, budget: int, label: str) -> Any:
    import torch

    if budget <= 0:
        return latent
    h, w = int(latent.shape[3]), int(latent.shape[4])
    per_frame = (h // 2) * (w // 2)
    t = int(latent.shape[2])
    if per_frame > budget:
        raise ValueError(
            f"{label}: one frame requires {per_frame} tokens, exceeding budget {budget}"
        )
    if per_frame * t <= budget:
        return latent
    kept = dedup_frame_indices(latent)
    if len(kept) < t:
        latent = latent[:, :, kept]
        t = int(latent.shape[2])
    if per_frame * t > budget:
        fit_t = max(1, budget // per_frame)
        if fit_t < t:
            idx = torch.linspace(0, t - 1, fit_t).round().long()
            latent = latent[:, :, idx]
    return latent.contiguous()


def visual_tokens(latent: Any) -> int:
    t, h, w = int(latent.shape[2]), int(latent.shape[3]), int(latent.shape[4])
    return t * math.ceil(h / 2) * math.ceil(w / 2)


def audio_tokens(latent: Any) -> int:
    return 2 * int(latent.shape[-1])


# --- media loaders ---


def load_image_tensor(path: Path) -> Any:
    import torch
    from PIL import Image, ImageOps

    with Image.open(path) as img:
        rgb = ImageOps.exif_transpose(img).convert("RGB")
        w, h = rgb.size
        arr = torch.frombuffer(bytearray(rgb.tobytes()), dtype=torch.uint8).reshape(h, w, 3)
    return (arr.float() / 255.0).unsqueeze(0).clamp(0.0, 1.0).contiguous()


def load_mask_tensor(path: Path) -> Any:
    import torch
    from PIL import Image, ImageOps

    with Image.open(path) as img:
        gray = ImageOps.exif_transpose(img).convert("L")
        w, h = gray.size
        arr = torch.frombuffer(bytearray(gray.tobytes()), dtype=torch.uint8).reshape(h, w)
    return (arr.float() / 255.0).unsqueeze(0).clamp(0.0, 1.0).contiguous()


def _parse_rate(raw: Any) -> float:
    if raw is None:
        return 0.0
    text = str(raw).strip()
    if not text:
        return 0.0
    try:
        if "/" in text:
            num_s, den_s = text.split("/", 1)
            numer, denom = float(num_s), float(den_s)
            if not math.isfinite(numer) or not math.isfinite(denom) or numer <= 0 or denom <= 0:
                return 0.0
            return numer / denom
        value = float(text)
    except ValueError:
        return 0.0
    return value if math.isfinite(value) and value > 0 else 0.0


def _stream_rotation_degrees(stream: dict[str, Any]) -> int:
    side_data = stream.get("side_data_list")
    if isinstance(side_data, list):
        for entry in side_data:
            if isinstance(entry, dict) and entry.get("rotation") is not None:
                try:
                    angle = float(entry["rotation"])
                except (TypeError, ValueError):
                    continue
                if math.isfinite(angle):
                    return round(angle)
    tags = stream.get("tags")
    if isinstance(tags, dict):
        for key, value in tags.items():
            if isinstance(key, str) and key.lower() == "rotate" and value is not None:
                try:
                    angle = float(value)
                except (TypeError, ValueError):
                    continue
                if math.isfinite(angle):
                    return round(angle)
    return 0


def load_video_tensor(
    path: Path, *, decode_size: Callable[[int, int], tuple[int, int]] | None = None
) -> tuple[Any, float]:
    """Decodes a clip to float RGB frames in [0, 1].

    `decode_size` maps the displayed source size to the size to decode at; ffmpeg scales while
    decoding and frames are read one at a time, so peak memory follows the decoded size.
    """
    import torch

    probe_out = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_streams",
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
        timeout=120,
    ).stdout
    streams = json.loads(probe_out).get("streams") or []
    if not streams:
        raise ValueError(f"{path.name} contains no video stream")
    stream = streams[0]
    width, height = int(stream["width"]), int(stream["height"])
    # ffmpeg auto-rotates rawvideo output using display rotation metadata.
    if abs(_stream_rotation_degrees(stream)) % 180 == 90:
        width, height = height, width
    fps = _parse_rate(stream.get("avg_frame_rate"))
    if fps <= 0:
        fps = _parse_rate(stream.get("r_frame_rate"))
    if fps <= 0:
        raise ValueError(
            f"{path.name} has no valid frame rate "
            f"(avg_frame_rate={stream.get('avg_frame_rate')!r}, "
            f"r_frame_rate={stream.get('r_frame_rate')!r})"
        )
    out_w, out_h = decode_size(width, height) if decode_size else (width, height)
    command = ["ffmpeg", "-nostdin", "-v", "error", "-i", str(path)]
    if (out_w, out_h) != (width, height):
        command += ["-vf", f"scale={out_w}:{out_h}:flags=lanczos"]
    command += ["-f", "rawvideo", "-pix_fmt", "rgb24", "-"]
    frame_bytes = out_w * out_h * 3
    if frame_bytes <= 0:
        raise ValueError(f"{path.name} has invalid dimensions {out_w}x{out_h}")
    raw_frames: list[Any] = []
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        assert proc.stdout is not None
        while chunk := proc.stdout.read(frame_bytes):
            if len(chunk) != frame_bytes:
                proc.kill()
                raise ValueError(f"{path.name} decoded to an unexpected byte length")
            raw_frames.append(torch.frombuffer(bytearray(chunk), dtype=torch.uint8))
        stderr = proc.stderr.read() if proc.stderr else b""
        if proc.wait(timeout=600) != 0:
            raise subprocess.CalledProcessError(proc.returncode, command, stderr=stderr)
    if not raw_frames:
        raise ValueError(f"{path.name} decoded to an unexpected byte length")
    frames = torch.empty((len(raw_frames), out_h, out_w, 3), dtype=torch.float32)
    for index in range(len(raw_frames)):
        frames[index] = raw_frames[index].reshape(out_h, out_w, 3).float() / 255.0
        raw_frames[index] = None
    return frames, fps


def _load_wav_stdlib(path: Path) -> tuple[Any, int]:
    import struct

    import torch

    with wave.open(str(path), "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        sample_rate = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)
    if channels not in (1, 2) or n_frames < 1:
        raise ValueError(f"{path.name} must be a non-empty mono or stereo WAV file")
    if sampwidth == 2:
        values = struct.unpack(f"<{n_frames * channels}h", raw)
        tensor = torch.tensor(values, dtype=torch.float32) / 32768.0
    elif sampwidth == 4:
        values = struct.unpack(f"<{n_frames * channels}i", raw)
        tensor = torch.tensor(values, dtype=torch.float32) / 2147483648.0
    elif sampwidth == 1:
        values = struct.unpack(f"<{n_frames * channels}B", raw)
        tensor = (torch.tensor(values, dtype=torch.float32) - 128.0) / 128.0
    else:
        raise ValueError(f"unsupported WAV sample width {sampwidth} bytes in {path.name}")
    waveform = tensor.reshape(n_frames, channels).transpose(0, 1).unsqueeze(0).contiguous()
    return waveform, int(sample_rate)


def load_audio_tensor(path: Path) -> tuple[Any, int]:
    import torch

    try:
        probe_out = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=sample_rate,channels",
                "-of",
                "json",
                str(path),
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=120,
        ).stdout
        streams = json.loads(probe_out).get("streams") or []
        if not streams:
            raise ValueError(f"{path.name} contains no audio stream")
        source_sr = int(streams[0]["sample_rate"])
        channels = min(2, max(1, int(streams[0].get("channels", 1))))
        decoded = subprocess.run(
            [
                "ffmpeg",
                "-nostdin",
                "-v",
                "error",
                "-i",
                str(path),
                "-ac",
                str(channels),
                "-ar",
                str(source_sr),
                "-f",
                "f32le",
                "-",
            ],
            capture_output=True,
            check=True,
            timeout=600,
        ).stdout
        if len(decoded) < 4 * channels or len(decoded) % (4 * channels) != 0:
            raise ValueError(f"{path.name} decoded to an unexpected audio byte length")
        n_samples = len(decoded) // (4 * channels)
        tensor = torch.frombuffer(bytearray(decoded), dtype=torch.float32).reshape(
            n_samples, channels
        )
        return tensor.transpose(0, 1).unsqueeze(0).contiguous(), source_sr
    except FileNotFoundError:
        if path.suffix.lower() == ".wav":
            return _load_wav_stdlib(path)
        raise


def prepare_audio_waveform(waveform: Any, sample_rate: int) -> tuple[Any, float]:
    """Validate [1, C, L], upmix mono -> stereo [1, 2, L], resample to 32 kHz."""
    import torch
    import torch.nn.functional as F

    if (
        not isinstance(waveform, torch.Tensor)
        or waveform.ndim != 3
        or waveform.shape[0] != 1
        or waveform.shape[1] not in (1, 2)
        or waveform.shape[-1] < 1
    ):
        raise ValueError("audio waveform must have shape [1, 1|2, samples] with samples >= 1")
    if not waveform.is_floating_point() or not torch.isfinite(waveform).all():
        raise ValueError("audio waveform must contain finite floating-point samples")
    if not _is_int(sample_rate) or sample_rate <= 0:
        raise ValueError(f"invalid audio sample rate {sample_rate!r}")
    duration_seconds = float(waveform.shape[-1]) / float(sample_rate)
    audio = waveform.float()
    if audio.shape[1] == 1:
        audio = audio.repeat(1, 2, 1)
    if sample_rate != AUDIO_SAMPLE_RATE:
        try:
            from torchaudio.functional import resample

            audio = resample(audio, sample_rate, AUDIO_SAMPLE_RATE)
        except ImportError:
            target_len = max(1, round(int(audio.shape[-1]) * AUDIO_SAMPLE_RATE / sample_rate))
            audio = F.interpolate(audio, size=target_len, mode="linear", align_corners=False)
    return audio.contiguous(), duration_seconds


# --- VAE loading & encoding ---


def load_vaes(
    workspace: Path,
    *,
    need_video: bool,
    need_audio: bool,
    device: str,
    hf_token: str | None = None,
) -> tuple[Any, Any]:
    from safetensors.torch import load_file

    say(f"downloading vaes (video={str(need_video).lower()}, audio={str(need_audio).lower()})")
    vae_files = _h3_recipe()["download_vaes"](
        workspace, video=need_video, audio=need_audio, hf_token=hf_token
    )
    toolkit_root = aitoolkit_directory()
    if toolkit_root not in sys.path:
        sys.path.insert(0, toolkit_root)
    video_vae = None
    audio_vae = None
    if need_video:
        from extensions_built_in.diffusion_models.minimax_h3.src.vae import MiniMaxH3VideoVAE

        state = load_file(str(vae_files["video"]))
        video_vae = MiniMaxH3VideoVAE.load_from_state_dict(state).to(device)
    if need_audio:
        from extensions_built_in.diffusion_models.minimax_h3.src.audio_vae import MiniMaxH3AudioVAE

        state = load_file(str(vae_files["audio"]))
        audio_vae = MiniMaxH3AudioVAE.load_from_state_dict(state).to(device)
    return video_vae, audio_vae


def encode_visual(video_vae: Any, frames_bhwc: Any, device: str) -> Any:
    """Encode [T, H, W, 3] in [0, 1] via MiniMaxH3VideoVAE (deterministic sample=False)."""
    import torch

    pixels = frames_bhwc[..., :3].permute(3, 0, 1, 2).unsqueeze(0).float() * 2.0 - 1.0
    with torch.no_grad():
        latent = video_vae.encode(pixels.to(device=device), sample=False, fp16_round=False)
    if latent.ndim == 4:
        latent = latent.unsqueeze(2)
    if (
        latent.ndim != 5
        or latent.shape[0] != 1
        or latent.shape[1] != 24
        or not torch.isfinite(latent).all()
    ):
        raise ValueError(f"video VAE returned invalid latent shape {tuple(latent.shape)}")
    return latent.detach().cpu().contiguous()


def encode_audio_stereo(audio_vae: Any, stereo_32k: Any, device: str) -> Any:
    """Encode [1, 2, L] stereo 32 kHz audio in 10 s (320,000-sample) chunks -> [1, 32, 2, T]."""
    import torch

    chunk_samples = max(AUDIO_HOP_LENGTH, round(AUDIO_CHUNK_SECONDS * 40) * AUDIO_HOP_LENGTH)
    chunks = []
    with torch.no_grad():
        for start in range(0, int(stereo_32k.shape[-1]), chunk_samples):
            piece = stereo_32k[..., start : start + chunk_samples]
            # ai-toolkit's MiniMaxH3AudioVAE encodes mono [B, 1, L]; stereo rides on batch dim.
            batch = piece.reshape(2, 1, -1).to(device=device, dtype=torch.float32)
            encoded = audio_vae.encode(batch).detach().cpu()
            if encoded.ndim != 3 or encoded.shape[0] != 2 or encoded.shape[1] != 32:
                raise ValueError(f"audio VAE returned invalid latent shape {tuple(encoded.shape)}")
            chunks.append(encoded.unsqueeze(0).permute(0, 2, 1, 3))
    latent = torch.cat(chunks, dim=-1).contiguous()
    if not torch.isfinite(latent).all():
        raise ValueError("audio VAE returned non-finite latent values")
    return latent


# --- preview image generation ---


def _render_preview_png(
    visual_frames: list[Any], audio_waveforms: list[Any], destination: Path
) -> None:
    import torch
    from PIL import Image, ImageDraw

    if visual_frames:
        selected = visual_frames[:4]
        pil_frames = []
        for frame in selected:
            h, w = int(frame.shape[0]), int(frame.shape[1])
            u8 = (frame.clamp(0.0, 1.0) * 255.0).round().to(torch.uint8)
            pil_frames.append(Image.frombytes("RGB", (w, h), _tensor_u8_bytes(u8)))
        cols = 1 if len(pil_frames) == 1 else 2
        rows = 1 if len(pil_frames) <= 2 else 2
        cell = 256 if cols == 2 else 512
        canvas = Image.new("RGB", (cols * cell, rows * cell), (24, 24, 26))
        for idx, tile in enumerate(pil_frames):
            r, c = divmod(idx, cols)
            scale = min(cell / tile.width, cell / tile.height)
            rw, rh = max(1, round(tile.width * scale)), max(1, round(tile.height * scale))
            fitted = tile.resize((rw, rh), Image.Resampling.LANCZOS)
            canvas.paste(fitted, (c * cell + (cell - rw) // 2, r * cell + (cell - rh) // 2))
    else:
        width, height = 512, 256
        canvas = Image.new("RGB", (width, height), (24, 24, 26))
        draw = ImageDraw.Draw(canvas)
        mid = height // 2
        draw.line([(0, mid), (width, mid)], fill=(64, 64, 72), width=1)
        if audio_waveforms:
            mono = audio_waveforms[0].float().mean(dim=(0, 1))
            n = int(mono.shape[0])
            step = max(1, n // width)
            for x in range(width):
                lo = min(x * step, n - 1)
                hi = min(n, lo + step)
                amp = float(mono[lo:hi].abs().max()) if hi > lo else 0.0
                bar = max(1, int(min(1.0, amp) * (height * 0.42)))
                draw.line([(x, mid - bar), (x, mid + bar)], fill=(248, 99, 25), width=1)

    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".preview-", suffix=".png", dir=destination.parent)
    os.close(fd)
    try:
        canvas.save(tmp_name, format="PNG")
        os.replace(tmp_name, destination)
    finally:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)


# --- container writers ---


def _write_refpack(
    slug: str,
    entries: list[dict[str, Any]],
    *,
    encoder_class: str,
    destination: Path,
) -> tuple[str, int, str]:
    all_images = all(entry["kind"] == "image" for entry in entries)
    target = "h3" if all_images else "h3_video"
    tensors: dict[str, Any] = {}
    manifest_entries: list[dict[str, Any]] = []
    for idx, entry in enumerate(entries):
        record = {k: v for k, v in entry.items() if k not in ("latent", "vision", "audio_latent")}
        for field in ("latent", "vision", "audio_latent"):
            if field not in entry:
                continue
            key = f"references.{idx}.{field}"
            tensors[key] = entry[field].detach().cpu().contiguous().clone()
            record[f"{field}_key"] = key
        manifest_entries.append(record)
    manifest = {
        "format": REFPACK_FORMAT,
        "version": REFPACK_VERSION,
        "name": slug,
        "target": target,
        "source_target": "h3_video",
        "encoder_class": encoder_class,
        "entries": manifest_entries,
    }
    _atomic_save_safetensors(
        tensors, {REFPACK_META_KEY: json.dumps(manifest, ensure_ascii=False)}, destination
    )
    return target, destination.stat().st_size, _sha256_file(destination)


def _write_refmod_bundle(
    slug: str,
    members: list[tuple[dict[str, Any], Any]],
    destination: Path,
) -> tuple[int, str]:
    if not 1 <= len(members) <= MAX_SOURCES:
        raise ValueError(f"RefMod bundle must contain 1..{MAX_SOURCES} members")
    metadata = {
        "_format_version": REFMOD_BUNDLE_VERSION,
        "kind": "bundle",
        "name": slug,
        "members": [meta for meta, _ in members],
    }
    tensors = {
        f"ref_{idx}": tensor.detach().cpu().contiguous().clone()
        for idx, (_, tensor) in enumerate(members)
    }
    _atomic_save_safetensors(
        tensors, {REFMOD_META_KEY: json.dumps(metadata, ensure_ascii=False)}, destination
    )
    return destination.stat().st_size, _sha256_file(destination)


def _enforce_refmod_budget(
    members: list[tuple[dict[str, Any], Any]],
    *,
    max_tokens: int,
    policy: str,
    warnings: list[str],
) -> list[tuple[dict[str, Any], Any]]:
    if max_tokens <= 0:
        return members

    def member_tokens(meta: dict[str, Any], tensor: Any) -> int:
        return audio_tokens(tensor) if meta["kind"] == "audio" else visual_tokens(tensor)

    total = sum(member_tokens(meta, tensor) for meta, tensor in members)
    if total <= max_tokens:
        return members
    if policy == "error":
        raise ValueError(
            f"RefMod bundle requires {total} tokens, exceeding refmod_max_tokens={max_tokens}"
        )

    kept: list[tuple[dict[str, Any], Any]] = []
    used = 0
    for meta, tensor in members:
        remaining = max_tokens - used
        if remaining <= 0:
            break
        if meta["kind"] == "video":
            per_frame = (int(tensor.shape[3]) // 2) * (int(tensor.shape[4]) // 2)
            if per_frame <= remaining:
                trimmed = fit_video_token_budget(tensor, remaining, meta["name"])
                meta = {**meta, "latent_t": int(trimmed.shape[2])}
                used += visual_tokens(trimmed)
                kept.append((meta, trimmed))
        elif meta["kind"] == "audio":
            if remaining >= 2:
                max_t = remaining // 2
                trimmed = tensor[..., :max_t].contiguous()
                meta = {**meta, "latent_t": int(trimmed.shape[-1])}
                used += audio_tokens(trimmed)
                kept.append((meta, trimmed))
        else:
            cost = visual_tokens(tensor)
            if cost <= remaining:
                used += cost
                kept.append((meta, tensor))
    if not kept:
        raise ValueError(f"no single RefMod member fits within refmod_max_tokens={max_tokens}")
    warnings.append(
        f"RefMod truncated from {total} to {used} tokens ({len(kept)}/{len(members)} members kept) to fit budget {max_tokens}."
    )
    return kept


def _encoder_class_name(vae: Any) -> str:
    if vae is None:
        return "unspecified"
    cls = type(vae)
    return f"{cls.__module__}.{cls.__name__}"


def build_reference_asset(
    run_dir: Path,
    *,
    workspace: Path | None = None,
    vae_factory: Callable[..., tuple[Any, Any]] | None = None,
    image_loader: Callable[[Path], Any] | None = None,
    mask_loader: Callable[[Path], Any] | None = None,
    video_loader: Callable[..., tuple[Any, float]] | None = None,
    audio_loader: Callable[[Path], tuple[Any, int]] | None = None,
    device: str | None = None,
    hf_token: str | None = None,
) -> dict[str, Any]:
    input_dir = run_dir / INPUT_DIR
    output_dir = run_dir / OUTPUT_DIR
    raw_manifest = json.loads((input_dir / MANIFEST_FILE).read_text(encoding="utf-8"))
    manifest = validate_manifest(raw_manifest, input_dir=input_dir)

    import torch

    slug = manifest["slug"]
    formats = set(manifest["formats"])
    want_refpack = "refpack" in formats
    want_refmod = "refmod" in formats
    sources = manifest["sources"]

    n_img = sum(1 for s in sources if s["kind"] == "image")
    n_vid = sum(1 for s in sources if s["kind"] == "video")
    n_aud = sum(1 for s in sources if s["kind"] == "audio")
    say(
        f"starting {slug} ({len(sources)} sources: {n_img} image, {n_vid} video, {n_aud} audio; "
        f"formats={','.join(manifest['formats'])})"
    )

    need_video = (n_img + n_vid) > 0
    need_audio = n_aud > 0
    resolved_device = device or ("cuda" if torch.cuda.is_available() else "cpu")
    ws = (
        workspace
        if workspace is not None
        else Path(os.environ.get("PODAGENT_WORKSPACE", str(run_dir.parents[1])))
    )
    loader_factory = vae_factory or load_vaes
    video_vae, audio_vae = loader_factory(
        ws,
        need_video=need_video,
        need_audio=need_audio,
        device=resolved_device,
        hf_token=hf_token,
    )

    img_load = image_loader or load_image_tensor
    msk_load = mask_loader or load_mask_tensor
    vid_load = video_loader or load_video_tensor
    aud_load = audio_loader or load_audio_tensor

    refpack_visual_entries: list[dict[str, Any]] = []
    refpack_audio_entries: list[dict[str, Any]] = []
    refmod_members: list[tuple[dict[str, Any], Any]] = []
    receipt_sources: list[dict[str, Any]] = []
    preview_frames: list[Any] = []
    preview_audio: list[Any] = []
    warnings: list[str] = []

    visual_total_sources = n_img + n_vid
    visual_index = 0
    audio_index = 0
    any_refmod_masked = False

    for index, src in enumerate(sources, start=1):
        path = input_dir / src["filename"]
        kind = src["kind"]
        src_sha = _sha256_file(path)
        mask_file = src["mask_filename"]
        src_record: dict[str, Any] = {
            "filename": src["filename"],
            "original_name": src["original_name"],
            "kind": kind,
            "masked": bool(want_refmod and mask_file is not None),
            "sha256": src_sha,
            "refpack_width": None,
            "refpack_height": None,
            "refpack_frames": None,
            "refpack_latent_shape": None,
            "refmod_latent_shape": None,
            "duration_seconds": None,
            "sample_rate": None,
            "tokens_refpack": 0,
            "tokens_refmod": 0,
        }

        if kind == "image":
            visual_index += 1
            raw_img = img_load(path)
            if raw_img.ndim != 4 or raw_img.shape[0] != 1 or raw_img.shape[-1] != 3:
                raise ValueError(
                    f"{src['filename']} decoded to invalid image shape {tuple(raw_img.shape)}"
                )
            preview_frames.append(raw_img[0])
            h0, w0 = int(raw_img.shape[1]), int(raw_img.shape[2])
            rp_dims = ensure_min_size_dims(
                *resize_area_dims(
                    w0, h0, manifest["reference_megapixels"], short_edge=REFPACK_SHORT_EDGE_CAP
                )
            )
            rm_dims = ensure_min_size_dims(*resize_ref_dims(w0, h0, manifest["refmod_resolution"]))

            rp_latent = None
            if want_refpack:
                rp_pixels = _lanczos_resize_bhwc(raw_img, rp_dims[0], rp_dims[1])
                rp_latent = encode_visual(video_vae, rp_pixels, resolved_device)
                vision = rp_pixels[..., :3].detach().cpu().float().clamp(0.0, 1.0).contiguous()
                refpack_visual_entries.append(
                    {"kind": "image", "latent": rp_latent, "vision": vision}
                )
                src_record["refpack_width"] = rp_dims[0]
                src_record["refpack_height"] = rp_dims[1]
                src_record["refpack_frames"] = 1
                src_record["refpack_latent_shape"] = list(rp_latent.shape)
                src_record["tokens_refpack"] = visual_tokens(rp_latent)

            if want_refmod:
                if rp_latent is not None and rp_dims == rm_dims:
                    rm_latent = rp_latent.clone()
                else:
                    rm_pixels = _lanczos_resize_bhwc(raw_img, rm_dims[0], rm_dims[1])
                    rm_latent = encode_visual(video_vae, rm_pixels, resolved_device)
                tags = [f"separate ref {visual_index}/{visual_total_sources}"]
                if mask_file is not None:
                    mask_raw = msk_load(input_dir / mask_file)
                    mask_px = resize_mask_to_pixels(mask_raw, rm_dims[1], rm_dims[0])
                    rm_latent = mask_latent(
                        rm_latent,
                        mask_px,
                        background_retention=manifest["refmod_background_retention"],
                    )
                    any_refmod_masked = True
                    tags.append(f"masked (bg_retention={manifest['refmod_background_retention']})")
                rm_latent = rm_latent.to(torch.float16).contiguous()
                h_lat, w_lat = int(rm_latent.shape[3]), int(rm_latent.shape[4])
                if h_lat % 2 != 0 or w_lat % 2 != 0:
                    raise ValueError(
                        f"{src['filename']} produced odd RefMod latent dims {h_lat}x{w_lat}"
                    )
                member_meta = {
                    "_format_version": REFMOD_MEMBER_VERSION,
                    "name": f"{slug}_{visual_index:02d}",
                    "kind": "image",
                    "latent_h": h_lat,
                    "latent_w": w_lat,
                    "latent_t": 1,
                    "mode": "encode",
                    "source": "image",
                    "source_shape": f"1x{h_lat}x{w_lat}",
                    "pool": f"full-res {rm_dims[0]}x{rm_dims[1]}px (short-edge cap {manifest['refmod_resolution']}px)",
                    "optimize_steps": 0,
                    "tags": tags,
                    "description": manifest["description"],
                    "concept_type": manifest["concept_type"],
                    "sample_rate": AUDIO_SAMPLE_RATE,
                }
                refmod_members.append((member_meta, rm_latent))
                src_record["refmod_latent_shape"] = list(rm_latent.shape)
                src_record["tokens_refmod"] = visual_tokens(rm_latent)

        elif kind == "video":
            visual_index += 1
            source_size: list[tuple[int, int]] = []

            def decode_size(
                width: int, height: int, sizes: list[tuple[int, int]] = source_size
            ) -> tuple[int, int]:
                sizes.append((width, height))
                targets = [refmod_dims(width, height, manifest["refmod_resolution"])]
                if want_refpack:
                    targets.append(
                        refpack_dims(
                            width, height, manifest["reference_megapixels"], short_edge=None
                        )
                    )
                return video_decode_size(width, height, targets)

            raw_frames, fps = vid_load(path, decode_size=decode_size)
            source = source_size[0] if source_size else None
            if raw_frames.ndim != 4 or raw_frames.shape[0] < 1 or raw_frames.shape[-1] != 3:
                raise ValueError(
                    f"{src['filename']} decoded to invalid video shape {tuple(raw_frames.shape)}"
                )
            preview_frames.append(raw_frames[0])

            if want_refpack:
                aligned, orig_resampled = resample_video_refpack(
                    raw_frames, fps, manifest["video_frame_policy"]
                )
                rp_pixels = resize_for_refpack(
                    aligned, manifest["reference_megapixels"], short_edge=None, source_size=source
                )
                rp_latent = encode_visual(video_vae, rp_pixels, resolved_device)
                n_frames = int(rp_pixels.shape[0])
                vis_idx = list(range(0, n_frames, 12))
                vision = (
                    rp_pixels[vis_idx, ..., :3].detach().cpu().float().clamp(0.0, 1.0).contiguous()
                )
                timestamps = [i / TARGET_VIDEO_FPS for i in vis_idx]
                refpack_visual_entries.append(
                    {
                        "kind": "video",
                        "latent": rp_latent,
                        "vision": vision,
                        "timestamps": timestamps,
                        "frame_count": n_frames,
                        "fps": TARGET_VIDEO_FPS,
                        "original_resampled_frames": orig_resampled,
                        "frame_policy": manifest["video_frame_policy"],
                    }
                )
                src_record["refpack_width"] = int(rp_pixels.shape[2])
                src_record["refpack_height"] = int(rp_pixels.shape[1])
                src_record["refpack_frames"] = n_frames
                src_record["refpack_latent_shape"] = list(rp_latent.shape)
                src_record["tokens_refpack"] = visual_tokens(rp_latent)

            if want_refmod:
                sampled = sample_video_for_refmod(raw_frames)
                rm_pixels = resize_for_refmod(
                    sampled, manifest["refmod_resolution"], source_size=source
                )
                rm_latent = encode_visual(video_vae, rm_pixels, resolved_device)
                rm_kind = "image" if int(rm_latent.shape[2]) == 1 else "video"
                tags = [f"separate ref {visual_index}/{visual_total_sources}"]
                if mask_file is not None:
                    mask_raw = msk_load(input_dir / mask_file)
                    mask_px = resize_mask_to_pixels(
                        mask_raw, int(rm_pixels.shape[1]), int(rm_pixels.shape[2])
                    )
                    rm_latent = mask_latent(
                        rm_latent,
                        mask_px,
                        background_retention=manifest["refmod_background_retention"],
                    )
                    any_refmod_masked = True
                    tags.append(f"masked (bg_retention={manifest['refmod_background_retention']})")
                rm_latent = rm_latent.to(torch.float16).contiguous()
                t_lat, h_lat, w_lat = (
                    int(rm_latent.shape[2]),
                    int(rm_latent.shape[3]),
                    int(rm_latent.shape[4]),
                )
                if h_lat % 2 != 0 or w_lat % 2 != 0:
                    raise ValueError(
                        f"{src['filename']} produced odd RefMod latent dims {h_lat}x{w_lat}"
                    )
                member_meta = {
                    "_format_version": REFMOD_MEMBER_VERSION,
                    "name": f"{slug}_{visual_index:02d}",
                    "kind": rm_kind,
                    "latent_h": h_lat,
                    "latent_w": w_lat,
                    "latent_t": t_lat,
                    "mode": "encode",
                    "source": "video",
                    "source_shape": f"{t_lat}x{h_lat}x{w_lat}",
                    "pool": f"full-res {int(rm_pixels.shape[2])}x{int(rm_pixels.shape[1])}px (short-edge cap {manifest['refmod_resolution']}px)",
                    "optimize_steps": 0,
                    "tags": tags,
                    "description": manifest["description"],
                    "concept_type": manifest["concept_type"],
                    "sample_rate": AUDIO_SAMPLE_RATE,
                }
                refmod_members.append((member_meta, rm_latent))
                src_record["refmod_latent_shape"] = list(rm_latent.shape)
                src_record["tokens_refmod"] = visual_tokens(rm_latent)

        else:  # audio
            audio_index += 1
            raw_wave, source_sr = aud_load(path)
            stereo_32k, duration_seconds = prepare_audio_waveform(raw_wave, source_sr)
            preview_audio.append(stereo_32k)
            aud_latent = encode_audio_stereo(audio_vae, stereo_32k, resolved_device)
            src_record["duration_seconds"] = round(duration_seconds, 6)
            src_record["sample_rate"] = int(source_sr)

            if want_refpack:
                refpack_audio_entries.append(
                    {
                        "kind": "audio",
                        "audio_latent": aud_latent,
                        "ref_audio_t": int(aud_latent.shape[-1]),
                        "duration_seconds": duration_seconds,
                        "source_sample_rate": int(source_sr),
                        "vae_sample_rate": AUDIO_SAMPLE_RATE,
                    }
                )
                src_record["refpack_latent_shape"] = list(aud_latent.shape)
                src_record["tokens_refpack"] = audio_tokens(aud_latent)

            if want_refmod:
                max_ticks = round(AUDIO_MAX_SECONDS_REFMOD * 40)
                rm_aud = aud_latent[..., :max_ticks].contiguous()
                if int(rm_aud.shape[-1]) < int(aud_latent.shape[-1]):
                    warnings.append(
                        f"Audio {src['filename']} truncated to {AUDIO_MAX_SECONDS_REFMOD:g}s for RefMod."
                    )
                aud_concept = (
                    manifest["concept_type"]
                    if manifest["concept_type"] in AUDIO_CONCEPT_TYPES
                    else "voice"
                )
                member_meta = {
                    "_format_version": REFMOD_MEMBER_VERSION,
                    "name": f"{slug}_audio_{audio_index:02d}",
                    "kind": "audio",
                    "latent_h": 0,
                    "latent_w": 0,
                    "latent_t": int(rm_aud.shape[-1]),
                    "mode": "encode",
                    "source": "audio",
                    "source_shape": f"32x2x{int(rm_aud.shape[-1])}",
                    "pool": "audio 32kHz",
                    "optimize_steps": 0,
                    "tags": ["conceptstudio"],
                    "description": manifest["description"],
                    "concept_type": aud_concept,
                    "sample_rate": AUDIO_SAMPLE_RATE,
                }
                refmod_members.append((member_meta, rm_aud))
                src_record["refmod_latent_shape"] = list(rm_aud.shape)
                src_record["tokens_refmod"] = audio_tokens(rm_aud)

        receipt_sources.append(src_record)
        say(f"encoded {index}/{len(sources)} {src['filename']} ({kind})")

    if want_refmod:
        refmod_members = _enforce_refmod_budget(
            refmod_members,
            max_tokens=manifest["refmod_max_tokens"],
            policy=manifest["refmod_budget_policy"],
            warnings=warnings,
        )

    output_dir.mkdir(parents=True, exist_ok=True)
    artifacts: list[dict[str, Any]] = []

    visual_tokens_refpack = 0
    audio_tokens_total = 0
    if want_refpack and refpack_visual_entries:
        rel = f"refpack/{slug}.safetensors"
        target, size_bytes, digest = _write_refpack(
            slug,
            refpack_visual_entries,
            encoder_class=_encoder_class_name(video_vae),
            destination=output_dir / rel,
        )
        toks = sum(visual_tokens(e["latent"]) for e in refpack_visual_entries)
        visual_tokens_refpack = toks
        artifacts.append(
            {
                "kind": "refpack_visual",
                "path": rel,
                "format": REFPACK_FORMAT,
                "format_version": REFPACK_VERSION,
                "target": target,
                "entry_count": len(refpack_visual_entries),
                "entry_kinds": [e["kind"] for e in refpack_visual_entries],
                "tokens": toks,
                "size_bytes": size_bytes,
                "sha256": digest,
            }
        )
        say(f"wrote {rel} ({toks} tokens, {size_bytes} bytes)")

    if want_refpack and refpack_audio_entries:
        rel = f"refpack/{slug}-audio.safetensors"
        target, size_bytes, digest = _write_refpack(
            f"{slug}-audio",
            refpack_audio_entries,
            encoder_class=_encoder_class_name(audio_vae),
            destination=output_dir / rel,
        )
        toks = sum(audio_tokens(e["audio_latent"]) for e in refpack_audio_entries)
        audio_tokens_total = max(audio_tokens_total, toks)
        artifacts.append(
            {
                "kind": "refpack_audio",
                "path": rel,
                "format": REFPACK_FORMAT,
                "format_version": REFPACK_VERSION,
                "target": target,
                "entry_count": len(refpack_audio_entries),
                "entry_kinds": [e["kind"] for e in refpack_audio_entries],
                "tokens": toks,
                "size_bytes": size_bytes,
                "sha256": digest,
            }
        )
        say(f"wrote {rel} ({toks} tokens, {size_bytes} bytes)")

    visual_tokens_refmod = 0
    if want_refmod and refmod_members:
        rel = f"refmod/{slug}.safetensors"
        size_bytes, digest = _write_refmod_bundle(slug, refmod_members, output_dir / rel)
        vis_toks = sum(visual_tokens(t) for meta, t in refmod_members if meta["kind"] != "audio")
        aud_toks = sum(audio_tokens(t) for meta, t in refmod_members if meta["kind"] == "audio")
        visual_tokens_refmod = vis_toks
        audio_tokens_total = max(audio_tokens_total, aud_toks)
        total_toks = vis_toks + aud_toks
        artifacts.append(
            {
                "kind": "refmod",
                "path": rel,
                "format": REFMOD_FORMAT,
                "format_version": REFMOD_BUNDLE_VERSION,
                "target": MODEL_FAMILY,
                "entry_count": len(refmod_members),
                "entry_kinds": [meta["kind"] for meta, _ in refmod_members],
                "tokens": total_toks,
                "size_bytes": size_bytes,
                "sha256": digest,
            }
        )
        say(f"wrote {rel} ({total_toks} tokens, {size_bytes} bytes)")

    if want_refpack and visual_tokens_refpack + audio_tokens_total > REFPACK_HEAVY_TOKEN_WARNING:
        warnings.append(
            f"RefPack total ({visual_tokens_refpack + audio_tokens_total} tokens) exceeds {REFPACK_HEAVY_TOKEN_WARNING}; watch DiT attention VRAM."
        )

    preview_path = "preview.png"
    _render_preview_png(preview_frames, preview_audio, output_dir / preview_path)

    recipe = _h3_recipe()
    assets = recipe["ASSETS"]
    receipt = {
        "schema_version": SCHEMA_VERSION,
        "slug": slug,
        "name": manifest["name"],
        "trigger": manifest["trigger"],
        "role": manifest["role"],
        "concept_type": manifest["concept_type"],
        "description": manifest["description"],
        "model_family": MODEL_FAMILY,
        "vae_source_repo": recipe["MODEL"],
        "vae_source_revision": recipe["MODEL_REVISION"],
        "video_vae_file": assets["video_vae_path"] if need_video else None,
        "audio_vae_file": assets["audio_vae_path"] if need_audio else None,
        "reference_megapixels": manifest["reference_megapixels"],
        "refmod_resolution": manifest["refmod_resolution"],
        "refmod_masked": any_refmod_masked,
        "refmod_background_retention": manifest["refmod_background_retention"],
        "visual_tokens_refpack": visual_tokens_refpack,
        "visual_tokens_refmod": visual_tokens_refmod,
        "audio_tokens": audio_tokens_total,
        "preview_path": preview_path,
        "sources": receipt_sources,
        "artifacts": artifacts,
        "warnings": warnings,
        "created_at": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    _atomic_write_bytes(
        output_dir / "receipt.json",
        (json.dumps(receipt, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
    )
    say(
        f"complete {slug} (visual_refpack={visual_tokens_refpack}, "
        f"visual_refmod={visual_tokens_refmod}, audio={audio_tokens_total})"
    )
    return receipt


def run(run_dir: Path) -> int:
    try:
        params_path = run_dir / PARAMS_FILE
        if params_path.is_file():
            params = json.loads(params_path.read_text(encoding="utf-8"))
            if not isinstance(params, dict):
                raise ValueError(f"{PARAMS_FILE} must be a JSON object")
        build_reference_asset(run_dir)
    except (ValueError, json.JSONDecodeError) as error:
        say(f"error: {error}")
        return EXIT_BAD_INPUT
    except Exception as error:  # pragma: no cover - runtime/hardware failures
        say(f"error: {error}")
        return EXIT_FAILED
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--run", required=True, type=Path, help="the service's run directory")
    args = parser.parse_args(argv)
    return run(args.run.resolve())


if __name__ == "__main__":
    sys.exit(main())
