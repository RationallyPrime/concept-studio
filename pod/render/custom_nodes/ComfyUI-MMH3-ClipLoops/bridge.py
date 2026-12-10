"""Semantic bridge: a small adapter that nudges H3's encoded prompt before sampling.

A bridge is a three-layer MLP (5120 -> hidden -> hidden -> 5120) trained on H3's own text conditioning. It is applied
as ``h + alpha * (rescale(MLP(rms_norm(h))) - h)``, the method of the MiniMax-H3-Semantic-Bridge and BUNNY H3
Conditioning Bridge releases on Hugging Face, whose weights it loads. MMH3 • Models picks the file and strength;
every beat of a take is bridged the same way, including the per-window prompt segments H3 Forge keeps. Only text
tokens change: H3's token tags mark the picture tokens of a Ref2VA prompt, and those are kept as encoded, since the releases warn that bridging reference prompts can disturb reference audio.
"""

from pathlib import Path

import torch

FOLDER = "semantic_bridge"
TEXT_TAG = (
    1  # minimax_token_tags (comfy/text_encoders/minimax.py): 1 is text, 0 a picture's vision block
)
SEGMENTS = "h3forge_prompt_segments"
SEGMENT_TAGS = "h3forge_prompt_segment_tags"
MAGNITUDES = ("per_token", "global", "none")
_CACHE = {}


def spec(path, alpha, magnitude):
    """The bridge settings a take records and Generate applies, or None when no bridge is chosen."""
    if not path or alpha == 0:
        return None
    if magnitude not in MAGNITUDES:
        raise ValueError(f"magnitude must be one of {MAGNITUDES}, got {magnitude!r}")
    return {
        "file": Path(path).name,
        "path": str(path),
        "alpha": float(alpha),
        "magnitude": magnitude,
    }


def load(path, device, dtype):
    """The bridge's layers as (weight, bias) pairs on ``device``, cached by file and modification time."""
    key = (str(path), Path(path).stat().st_mtime, str(device), str(dtype))
    if key not in _CACHE:
        from safetensors.torch import load_file

        weights = load_file(str(path), device="cpu")
        layers = []
        for name in ("fc1", "fc2", "fc3"):
            weight, bias = weights.get(f"{name}.weight"), weights.get(f"{name}.bias")
            if weight is None or bias is None or weight.ndim != 2:
                raise ValueError(
                    f"{Path(path).name} is not a semantic bridge: {name} is missing or malformed."
                )
            layers.append((weight.to(device, dtype), bias.to(device, dtype)))
        if layers[0][0].shape[1] != 5120 or layers[2][0].shape[0] != 5120:
            raise ValueError(f"{Path(path).name} does not map H3's 5120-wide text conditioning.")
        _CACHE.clear()
        _CACHE[key] = layers
    return _CACHE[key]


def project(layers, x):
    for index, (weight, bias) in enumerate(layers):
        x = torch.nn.functional.linear(x, weight, bias)
        if index < len(layers) - 1:
            x = torch.nn.functional.silu(x)
    return x


def rms(x, dims):
    return torch.sqrt(x.float().pow(2).mean(dim=dims, keepdim=True) + 1e-8)


def bridge_tensor(context, tags, settings, layers):
    """One encoded prompt [1, T, 5120] with its text tokens bridged."""
    rows = (
        torch.ones(context.shape[1], dtype=torch.bool, device=context.device)
        if tags is None
        else tags.reshape(-1).to(context.device) == TEXT_TAG
    )
    if not bool(rows.any()):
        return context
    weight_dtype = layers[0][0].dtype
    h = context[:, rows].to(layers[0][0].device, weight_dtype)
    projected = project(layers, (h.float() / rms(h, -1)).to(weight_dtype)).float()
    if settings["magnitude"] == "per_token":
        projected = projected * (rms(h, -1) / rms(projected, -1))
    elif settings["magnitude"] == "global":
        projected = projected * (rms(h, (-2, -1)) / rms(projected, (-2, -1)))
    mixed = h.float() + settings["alpha"] * (projected - h.float())
    out = context.clone()
    out[:, rows] = mixed.to(context.device, context.dtype)
    return out


def apply(conditioning, settings, device=None):
    """Conditioning with every encoded prompt bridged: the main context and each H3 Forge beat segment."""
    if not settings:
        return conditioning
    device = device or (torch.device("cuda") if torch.cuda.is_available() else torch.device("cpu"))
    layers = load(
        settings["path"], device, torch.float16 if device.type == "cuda" else torch.float32
    )
    bridged = []
    for context, meta in conditioning:
        meta = dict(meta)
        context = bridge_tensor(context, meta.get("minimax_token_tags"), settings, layers)
        if SEGMENTS in meta:
            tags = meta.get(SEGMENT_TAGS) or (None,) * len(meta[SEGMENTS])
            meta[SEGMENTS] = tuple(
                bridge_tensor(segment, tag, settings, layers)
                for segment, tag in zip(meta[SEGMENTS], tags, strict=True)
            )
        meta["mmh3_semantic_bridge"] = {
            key: settings[key] for key in ("file", "alpha", "magnitude")
        }
        bridged.append([context, meta])
    return bridged
