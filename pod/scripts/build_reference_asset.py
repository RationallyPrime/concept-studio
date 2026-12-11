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
import runpy
import sys
import tempfile
from collections.abc import Callable, Generator
from contextlib import contextmanager
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace
from typing import Any

PARAMS_FILE = "reference-asset.json"
MANIFEST_FILE = "manifest.json"
INPUT_DIR = "inputs"
OUTPUT_DIR = "output"

containers = SimpleNamespace(
    **runpy.run_path(str(Path(__file__).with_name("reference_containers.py")))
)
REFMOD_MEMBER_VERSION = 4

media = runpy.run_path(str(Path(__file__).with_name("reference_media.py")))
manifest_rules = runpy.run_path(str(Path(__file__).with_name("reference_manifest.py")))
budget = manifest_rules["BUDGET"]
video_model = manifest_rules["H3"]["video"]
MIN_VAE_EDGE = budget["minimum_vae_edge"]
REFPACK_SHORT_EDGE_CAP = budget["refpack_short_edge_cap"]
SPATIAL_MULTIPLE = budget["spatial_multiple"]
LATENT_PATCH_EDGE = budget["latent_patch_edge"]
TARGET_VIDEO_FPS = float(video_model["fixed_fps"])
FIRST_VIDEO_FRAMES = video_model["frame_law"]["first"]
VIDEO_FRAME_STEP = video_model["frame_law"]["step"]
AUDIO_SAMPLE_RATE = budget["audio_sample_rate"]
AUDIO_HOP_LENGTH = budget["audio_hop_length"]
AUDIO_TICKS_PER_SECOND = AUDIO_SAMPLE_RATE / AUDIO_HOP_LENGTH
AUDIO_TOKENS_PER_TICK = budget["audio_tokens_per_tick"]
AUDIO_CHUNK_SECONDS = 10.0
AUDIO_MAX_SECONDS_REFMOD = budget["refmod_max_audio_seconds"]
REFPACK_HEAVY_TOKEN_WARNING = budget["refpack_heavy_token_warning"]
EXIT_FAILED = 1
EXIT_BAD_INPUT = 2


def say(message: str) -> None:
    print(f"[refasset] {message}", flush=True)


def aitoolkit_directory() -> str:
    return os.environ.get("AI_TOOLKIT_DIR", "/opt/ai-toolkit")


def _h3_recipe() -> dict[str, Any]:
    return runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))


def _sha256_file(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


@contextmanager
def _atomic_destination(destination: Path) -> Generator[Path, None, None]:
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=".refasset-", suffix=".tmp", dir=destination.parent)
    os.close(fd)
    temporary = Path(name)
    try:
        yield temporary
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def _atomic_save_safetensors(
    tensors: dict[str, Any], metadata: dict[str, str], destination: Path
) -> None:
    from safetensors.torch import save_file

    with _atomic_destination(destination) as temporary:
        save_file(tensors, str(temporary), metadata=metadata)


# --- geometry, sampling, and latent math (parity with ComfyUI-MiniMax-H3-RefPacks & H3Mod) ---


def _scaled_dims(
    width: int, height: int, scale: float, floor: int = SPATIAL_MULTIPLE
) -> tuple[int, int]:
    return (
        max(floor, round(width * scale / SPATIAL_MULTIPLE) * SPATIAL_MULTIPLE),
        max(floor, round(height * scale / SPATIAL_MULTIPLE) * SPATIAL_MULTIPLE),
    )


def resize_area_dims(
    width: int, height: int, megapixels: float, short_edge: int | None = None
) -> tuple[int, int]:
    if width <= 0 or height <= 0:
        raise ValueError(f"invalid source dimensions {width}x{height}")
    scale = min(1.0, math.sqrt(megapixels * 1_000_000.0 / (width * height)))
    if short_edge is not None:
        scale = min(scale, short_edge / min(width, height))
    return _scaled_dims(width, height, scale)


def resize_ref_dims(width: int, height: int, short_edge: int) -> tuple[int, int]:
    if width <= 0 or height <= 0:
        raise ValueError(f"invalid source dimensions {width}x{height}")
    scale = min(1.0, short_edge / min(width, height))
    return _scaled_dims(width, height, scale)


def ensure_min_size_dims(width: int, height: int, floor: int = MIN_VAE_EDGE) -> tuple[int, int]:
    if width >= floor and height >= floor:
        return width, height
    scale = floor / min(width, height)
    return _scaled_dims(width, height, scale, floor)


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


def refpack_dims(
    width: int, height: int, megapixels: float, *, short_edge: int | None = REFPACK_SHORT_EDGE_CAP
) -> tuple[int, int]:
    return ensure_min_size_dims(*resize_area_dims(width, height, megapixels, short_edge=short_edge))


def refmod_dims(width: int, height: int, short_edge: int) -> tuple[int, int]:
    return ensure_min_size_dims(*resize_ref_dims(width, height, short_edge=short_edge))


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
    n = max(FIRST_VIDEO_FRAMES, round(int(frames.shape[0]) * TARGET_VIDEO_FPS / fps))
    idx = (
        (torch.arange(n, device=frames.device) * fps / TARGET_VIDEO_FPS)
        .floor()
        .long()
        .clamp(max=int(frames.shape[0]) - 1)
    )
    sampled = frames[idx]
    original = n
    if frame_policy == "pad final frame":
        n += (FIRST_VIDEO_FRAMES - n) % VIDEO_FRAME_STEP
        if n > sampled.shape[0]:
            pad = sampled[-1:].expand(n - int(sampled.shape[0]), -1, -1, -1)
            sampled = torch.cat([sampled, pad], dim=0)
    else:
        n = snap_to_causal_grid(n)
        sampled = sampled[:n]
    return sampled.contiguous(), original


def snap_to_causal_grid(n_frames: int) -> int:
    if n_frames < 1:
        raise ValueError("video reference must contain at least 1 frame")
    if n_frames < FIRST_VIDEO_FRAMES:
        return 1
    return n_frames - (n_frames - FIRST_VIDEO_FRAMES) % VIDEO_FRAME_STEP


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
    per_frame = visual_tokens_per_frame(latent)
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


def visual_tokens_per_frame(latent: Any) -> int:
    return math.ceil(int(latent.shape[3]) / LATENT_PATCH_EDGE) * math.ceil(
        int(latent.shape[4]) / LATENT_PATCH_EDGE
    )


def visual_tokens(latent: Any) -> int:
    return int(latent.shape[2]) * visual_tokens_per_frame(latent)


def audio_tokens(latent: Any) -> int:
    return AUDIO_TOKENS_PER_TICK * int(latent.shape[-1])


# --- media loaders ---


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
    if not manifest_rules["_is_int"](sample_rate) or sample_rate <= 0:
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

    chunk_samples = max(
        AUDIO_HOP_LENGTH, round(AUDIO_CHUNK_SECONDS * AUDIO_TICKS_PER_SECOND) * AUDIO_HOP_LENGTH
    )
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
        pil_frames = []
        for frame in visual_frames:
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

    with _atomic_destination(destination) as temporary:
        canvas.save(temporary, format="PNG")


# --- container writers ---


def _write_refpack(
    slug: str,
    entries: list[dict[str, Any]],
    *,
    encoder_class: str,
    destination: Path,
) -> tuple[dict[str, Any], int, str]:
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
    header = containers.refpack(slug, encoder_class, manifest_entries)
    _atomic_save_safetensors(
        tensors, {containers.REFPACK_META_KEY: json.dumps(header, ensure_ascii=False)}, destination
    )
    return header, destination.stat().st_size, _sha256_file(destination)


def _write_refmod_bundle(
    slug: str,
    members: list[tuple[dict[str, Any], Any]],
    destination: Path,
) -> tuple[dict[str, Any], int, str]:
    if not 1 <= len(members) <= manifest_rules["MAX_SOURCES"]:
        raise ValueError(f"RefMod bundle must contain 1..{manifest_rules['MAX_SOURCES']} members")
    header = containers.refmod(slug, [meta for meta, _ in members])
    tensors = {
        f"ref_{idx}": tensor.detach().cpu().contiguous().clone()
        for idx, (_, tensor) in enumerate(members)
    }
    _atomic_save_safetensors(
        tensors, {containers.REFMOD_META_KEY: json.dumps(header, ensure_ascii=False)}, destination
    )
    return header, destination.stat().st_size, _sha256_file(destination)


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
            per_frame = visual_tokens_per_frame(tensor)
            if per_frame <= remaining:
                trimmed = fit_video_token_budget(tensor, remaining, meta["name"])
                meta = {**meta, "latent_t": int(trimmed.shape[2])}
                used += visual_tokens(trimmed)
                kept.append((meta, trimmed))
        elif meta["kind"] == "audio":
            if remaining >= AUDIO_TOKENS_PER_TICK:
                max_t = remaining // AUDIO_TOKENS_PER_TICK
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
    manifest = manifest_rules["validate_manifest"](raw_manifest, input_dir=input_dir)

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

    img_load = image_loader or media["load_image_tensor"]
    msk_load = mask_loader or media["load_mask_tensor"]
    vid_load = video_loader or media["load_video_tensor"]
    aud_load = audio_loader or media["load_audio_tensor"]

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
        src_record = containers.source_record(src, src_sha, want_refmod and mask_file is not None)

        if kind in ("image", "video"):
            visual_index += 1
            is_image = kind == "image"
            source_size: tuple[int, int] | None = None

            def decode_size(width: int, height: int) -> tuple[int, int]:
                nonlocal source_size
                source_size = (width, height)
                targets = [refmod_dims(width, height, manifest["refmod_resolution"])]
                if want_refpack:
                    targets.append(
                        refpack_dims(
                            width, height, manifest["reference_megapixels"], short_edge=None
                        )
                    )
                return video_decode_size(width, height, targets)

            frames, fps = (
                (img_load(path), TARGET_VIDEO_FPS)
                if is_image
                else vid_load(path, decode_size=decode_size)
            )
            if (
                frames.ndim != 4
                or frames.shape[-1] != 3
                or frames.shape[0] < 1
                or (is_image and frames.shape[0] != 1)
            ):
                raise ValueError(
                    f"{src['filename']} decoded to invalid {kind} shape {tuple(frames.shape)}"
                )
            width, height = source_size or (int(frames.shape[2]), int(frames.shape[1]))
            rp_dims = refpack_dims(
                width,
                height,
                manifest["reference_megapixels"],
                short_edge=REFPACK_SHORT_EDGE_CAP if is_image else None,
            )
            rm_dims = refmod_dims(width, height, manifest["refmod_resolution"])
            if len(preview_frames) < 4:
                # A slice would keep the complete video tensor alive until preview output.
                preview_frames.append(frames[0].clone())

            rp_latent = None
            if want_refpack:
                rp_frames = frames
                entry = {"kind": kind}
                if not is_image:
                    rp_frames, original = resample_video_refpack(
                        frames, fps, manifest["video_frame_policy"]
                    )
                    count = int(rp_frames.shape[0])
                    entry.update(
                        timestamps=[i / TARGET_VIDEO_FPS for i in range(0, count, 12)],
                        frame_count=count,
                        fps=TARGET_VIDEO_FPS,
                        original_resampled_frames=original,
                        frame_policy=manifest["video_frame_policy"],
                    )
                rp_pixels = _lanczos_resize_bhwc(rp_frames, *rp_dims)
                rp_latent = encode_visual(video_vae, rp_pixels, resolved_device)
                vision = (
                    rp_pixels[::12, ..., :3].detach().cpu().float().clamp(0.0, 1.0).contiguous()
                )
                refpack_visual_entries.append({**entry, "latent": rp_latent, "vision": vision})
                src_record.update(
                    refpack_width=rp_dims[0],
                    refpack_height=rp_dims[1],
                    refpack_frames=int(rp_pixels.shape[0]),
                    refpack_latent_shape=list(rp_latent.shape),
                    tokens_refpack=visual_tokens(rp_latent),
                )

            if want_refmod:
                if is_image and rp_latent is not None and rp_dims == rm_dims:
                    rm_latent = rp_latent.clone()
                else:
                    sampled = frames if is_image else sample_video_for_refmod(frames)
                    rm_pixels = _lanczos_resize_bhwc(sampled, *rm_dims)
                    rm_latent = encode_visual(video_vae, rm_pixels, resolved_device)
                tags = [f"separate ref {visual_index}/{visual_total_sources}"]
                if mask_file is not None:
                    mask_px = resize_mask_to_pixels(
                        msk_load(input_dir / mask_file), rm_dims[1], rm_dims[0]
                    )
                    retention = manifest["refmod_background_retention"]
                    rm_latent = mask_latent(rm_latent, mask_px, background_retention=retention)
                    any_refmod_masked = True
                    tags.append(f"masked (bg_retention={retention})")
                rm_latent = rm_latent.to(torch.float16).contiguous()
                latent_t = 1 if is_image else int(rm_latent.shape[2])
                h_lat, w_lat = int(rm_latent.shape[3]), int(rm_latent.shape[4])
                if h_lat % LATENT_PATCH_EDGE or w_lat % LATENT_PATCH_EDGE:
                    raise ValueError(
                        f"{src['filename']} produced odd RefMod latent dims {h_lat}x{w_lat}"
                    )
                member_meta = {
                    "_format_version": REFMOD_MEMBER_VERSION,
                    "name": f"{slug}_{visual_index:02d}",
                    "kind": "image" if latent_t == 1 else "video",
                    "latent_h": h_lat,
                    "latent_w": w_lat,
                    "latent_t": latent_t,
                    "mode": "encode",
                    "source": kind,
                    "source_shape": f"{latent_t}x{h_lat}x{w_lat}",
                    "pool": f"full-res {rm_dims[0]}x{rm_dims[1]}px (short-edge cap {manifest['refmod_resolution']}px)",
                    "optimize_steps": 0,
                    "tags": tags,
                    "description": manifest["description"],
                    "concept_type": manifest["concept_type"],
                    "sample_rate": AUDIO_SAMPLE_RATE,
                }
                refmod_members.append((member_meta, rm_latent))
                src_record.update(
                    refmod_latent_shape=list(rm_latent.shape),
                    tokens_refmod=visual_tokens(rm_latent),
                )

        else:  # audio
            audio_index += 1
            raw_wave, source_sr = aud_load(path)
            stereo_32k, duration_seconds = prepare_audio_waveform(raw_wave, source_sr)
            if not need_video and not preview_audio:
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
                max_ticks = round(AUDIO_MAX_SECONDS_REFMOD * AUDIO_TICKS_PER_SECOND)
                rm_aud = aud_latent[..., :max_ticks].contiguous()
                if int(rm_aud.shape[-1]) < int(aud_latent.shape[-1]):
                    warnings.append(
                        f"Audio {src['filename']} truncated to {AUDIO_MAX_SECONDS_REFMOD:g}s for RefMod."
                    )
                aud_concept = (
                    manifest["concept_type"]
                    if manifest["concept_type"] in manifest_rules["AUDIO_CONCEPT_TYPES"]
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
    for kind, entries, asset_name, encoder in (
        ("refpack_visual", refpack_visual_entries, slug, video_vae),
        ("refpack_audio", refpack_audio_entries, f"{slug}-audio", audio_vae),
    ):
        if not entries:
            continue
        rel = f"refpack/{asset_name}.safetensors"
        header, size_bytes, digest = _write_refpack(
            asset_name,
            entries,
            encoder_class=_encoder_class_name(encoder),
            destination=output_dir / rel,
        )
        if kind == "refpack_visual":
            tokens = visual_tokens_refpack = sum(visual_tokens(e["latent"]) for e in entries)
        else:
            tokens = audio_tokens_total = sum(audio_tokens(e["audio_latent"]) for e in entries)
        artifacts.append(containers.artifact(kind, rel, header, tokens, size_bytes, digest))

    visual_tokens_refmod = 0
    if want_refmod and refmod_members:
        rel = f"refmod/{slug}.safetensors"
        header, size_bytes, digest = _write_refmod_bundle(slug, refmod_members, output_dir / rel)
        vis_toks = sum(visual_tokens(t) for meta, t in refmod_members if meta["kind"] != "audio")
        aud_toks = sum(audio_tokens(t) for meta, t in refmod_members if meta["kind"] == "audio")
        visual_tokens_refmod = vis_toks
        audio_tokens_total = max(audio_tokens_total, aud_toks)
        total_toks = vis_toks + aud_toks
        artifacts.append(containers.artifact("refmod", rel, header, total_toks, size_bytes, digest))

    if want_refpack and visual_tokens_refpack + audio_tokens_total > REFPACK_HEAVY_TOKEN_WARNING:
        warnings.append(
            f"RefPack total ({visual_tokens_refpack + audio_tokens_total} tokens) exceeds {REFPACK_HEAVY_TOKEN_WARNING}; watch DiT attention VRAM."
        )

    preview_path = "preview.png"
    _render_preview_png(preview_frames, preview_audio, output_dir / preview_path)

    recipe = _h3_recipe()
    assets = recipe["ASSETS"]
    receipt = {
        "schema_version": manifest_rules["SCHEMA_VERSION"],
        "slug": slug,
        "name": manifest["name"],
        "trigger": manifest["trigger"],
        "role": manifest["role"],
        "concept_type": manifest["concept_type"],
        "description": manifest["description"],
        "model_family": manifest_rules["MODEL_FAMILY"],
        "vae_source_repo": recipe["MODEL"],
        "vae_source_revision": recipe["MODEL_REVISION"],
        "video_vae_file": assets["video_vae_path"] if need_video else None,
        "audio_vae_file": assets["audio_vae_path"] if need_audio else None,
        "reference_megapixels": manifest["reference_megapixels"],
        "refmod_resolution": manifest["refmod_resolution"],
        "refmod_max_tokens": manifest["refmod_max_tokens"],
        "video_frame_policy": manifest["video_frame_policy"],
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
    with _atomic_destination(output_dir / "receipt.json") as temporary:
        temporary.write_text(
            json.dumps(receipt, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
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
    except ValueError as error:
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
