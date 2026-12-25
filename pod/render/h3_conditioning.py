"""Private Qwen-to-Ref2VA handoff. Never carry prompt strings or reference pixels."""

import hashlib
import json
from copy import deepcopy

import torch
from safetensors import safe_open
from safetensors.torch import save_file

from pod.scripts import render_serverless as transport

from . import h3_components as components

FILENAME = "conditioning.safetensors"


def binding(payload, revision):
    # The sampler, not Qwen, owns the random streams. Retain every other graph
    # setting and the verified digests of the actual (possibly assembled) assets.
    graph = deepcopy(payload["graph"])
    graph["15"]["inputs"].pop("seed", None)
    graph["71"]["inputs"].pop("base_seed", None)
    prompts = graph["35"]["inputs"]
    beats = json.loads(prompts["shots_json"])
    for beat in beats:
        beat.pop("seed_offset", None)
    prompts["shots_json"] = beats
    assets = {name: x["sha256"] for name, x in payload.get("assets", {}).items()}
    key = json.dumps([revision, graph, assets], sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(key.encode()).hexdigest()


def save(path, state, key):
    # The first DiT operation casts these hidden states to BF16. Cast before
    # transport instead, halving the payload while preserving the DiT input.
    tensors = {"prompt_embeds": state.prompt_embeds}
    if state.get("negative_embeds") is not None:
        tensors["negative_embeds"] = state.negative_embeds
    save_file(
        {k: t.bfloat16().cpu().contiguous() for k, t in tensors.items()},
        path,
        metadata={"binding": key},
    )


def restore(root, asset, key, state, clip, tokenizer, device):
    if not isinstance(asset, dict) or asset.keys() != {"url", "bytes", "sha256"}:
        raise ValueError("Supply a pinned conditioning file with URL, size and digest")
    if type(asset["bytes"]) is not int or not 0 < asset["bytes"] <= 256 << 20:
        raise ValueError("Unexpected conditioning file length")
    path = transport.download(asset, root / "assets")
    with safe_open(path, framework="pt", device="cpu") as source:
        if source.metadata() != {"binding": key}:
            raise ValueError("The conditioning file belongs to another take")
        # Rebuild modality tags locally from the pinned tokenizer and actual
        # picture geometry. Never trust supplied indices in the CUDA kernels.
        counts = []
        for ref in state.normalized_references:
            if ref.kind == "image":
                height, width = components.vision_size(*ref.image.size)
                counts.append((height // 32) * (width // 32))
        ids, tags = components.presentation(state, clip, tokenizer, counts)
        lengths = {"prompt_embeds": len(ids)}
        if clip["negative"]:
            lengths["negative_embeds"] = len(
                tokenizer(clip["negative"], add_special_tokens=False)["input_ids"]
            )
        if set(source.keys()) != set(lengths):
            raise ValueError("Unexpected conditioning tensors")
        for name, rows in lengths.items():
            t = source.get_tensor(name)
            if (
                t.shape != (1, rows, components.QWEN_WIDTH)
                or t.dtype != torch.bfloat16
                or not torch.isfinite(t).all()
            ):
                raise ValueError("Invalid conditioning values or shape")
            state.set(name, t.to(device))
        state.set("text_token_tags", torch.tensor(tags, dtype=torch.long))
