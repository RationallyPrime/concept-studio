"""One app-frozen LTX clip on an isolated RunPod queue. No runtime weight downloads."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import os
import re
import subprocess
import tempfile
import time
from collections.abc import Iterator
from fractions import Fraction
from pathlib import Path

# The shared base image probes every script under python -I without siblings or the SDK.
if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check", action="store_true", help="verify the recipe and weight pins on CPU"
    )
    args = parser.parse_args()

import render_serverless as worker

TEMPLATE = Path("/opt/render/ltx-clip.json")
WEIGHTS = Path("/opt/render/weights.txt")

INGREDIENTS_BACKBONES = {
    "bf16": (
        "ltx-2.5-22b-distilled-transformer-bf16.safetensors",
        "gemma4-12b-with-proj-ltx-2.5-bf16.safetensors",
    ),
    "int8": (
        "ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors",
        "gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors",
    ),
}
INGREDIENTS_ADAPTER = "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors"
INGREDIENTS_MIN_FRAMES = 121
PIXEL_UPSCALE_ADAPTER = "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors"


def _load_template() -> dict:
    # JSONEncoder emits integral doubles (including the fixed CFG) as JSON integers.
    return json.loads(
        TEMPLATE.read_text(),
        parse_float=lambda s: int(float(s)) if float(s).is_integer() else float(s),
    )


def _prune_reachable(template: dict) -> dict:
    nodes: dict = {}
    pending = ["71"]
    while pending:
        node = pending.pop()
        if node in nodes:
            continue
        nodes[node] = template[node]
        for value in nodes[node]["inputs"].values():
            if isinstance(value, list) and len(value) == 2 and isinstance(value[0], str):
                pending.append(value[0])
    return nodes


def recipe(keys: int = 0) -> dict:
    """Keep only the branch of the bundled LTXClip recipe that reaches SaveVideo."""
    template = _load_template()
    if keys == 1:
        template["av"]["inputs"]["video_latent"] = ["firstInPlace", 0]
        template["refineAV"]["inputs"]["video_latent"] = ["refineInPlace", 0]
    elif keys == 2:
        template["guider"]["inputs"].update(positive=["lastGuide", 0], negative=["lastGuide", 1])
        template["av"]["inputs"]["video_latent"] = ["lastGuide", 2]
        template["sample"]["inputs"]["sampler"] = ["keySampler", 0]
        template["split"]["inputs"]["av_latent"] = ["sample", 1]
        template["decodeVideo"]["inputs"]["samples"] = ["crop", 2]
        template["decodeAudio"]["inputs"]["samples"] = ["split", 1]
    return _prune_reachable(template)


def ingredients_recipe(backbone: str = "bf16") -> dict:
    """F08 / L04 LTX-2.5 Ingredients graph on the requested paired backbone (no silent substitution)."""
    if backbone not in INGREDIENTS_BACKBONES:
        raise ValueError("Unsupported LTX Ingredients backbone.")
    transformer, encoder = INGREDIENTS_BACKBONES[backbone]
    template = _load_template()
    template["model"]["inputs"]["unet_name"] = transformer
    template["encoder"]["inputs"]["clip_name"] = encoder
    template["portrait"] = {"class_type": "LoadImage", "inputs": {"image": ""}}
    template["sheetRepeat"] = {
        "class_type": "RepeatImageBatch",
        "inputs": {"image": ["portrait", 0], "amount": INGREDIENTS_MIN_FRAMES},
    }
    template["ic"] = {
        "class_type": "LTXICLoRALoaderModelOnly",
        "inputs": {
            "model": ["model", 0],
            "lora_name": INGREDIENTS_ADAPTER,
            "strength_model": 1,
        },
    }
    template["baseReference"] = {
        "class_type": "LTXAddVideoICLoRAGuide",
        "inputs": {
            "positive": ["conditioning", 0],
            "negative": ["conditioning", 1],
            "latent": ["video", 0],
            "vae": ["videoVAE", 0],
            "image": ["sheetRepeat", 0],
            "frame_idx": 0,
            "strength": 1,
            "latent_downscale_factor": 1,
            "crop": "disabled",
            "use_tiled_encode": False,
            "tile_size": 256,
            "tile_overlap": 64,
            "use_streaming": False,
            "tile_frames": 97,
        },
    }
    template["baseCFG"] = {
        "class_type": "CFGGuider",
        "inputs": {
            "model": ["ic", 0],
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "cfg": 1,
        },
    }
    template["baseTrim"] = {
        "class_type": "LTXVCropGuides",
        "inputs": {
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "latent": ["split", 0],
        },
    }
    template["av"]["inputs"]["video_latent"] = ["baseReference", 2]
    template["sample"]["inputs"]["guider"] = ["baseCFG", 0]
    template["decodeVideo"]["inputs"]["samples"] = ["baseTrim", 2]
    template["decodeAudio"]["inputs"]["samples"] = ["split", 1]
    return _prune_reachable(template)


def draft_recipe(keys: int = 0) -> dict:
    """F26 single-stage LTX-2.5 draft graph (0 or 1 key, no latent upscaler or second sampler)."""
    if keys not in (0, 1):
        raise ValueError("Single-stage LTX draft supports only text-only or first-frame takes.")
    template = _load_template()
    if keys == 1:
        template["av"]["inputs"]["video_latent"] = ["firstInPlace", 0]
    template["decodeVideo"]["inputs"]["samples"] = ["split", 0]
    template["decodeAudio"]["inputs"]["samples"] = ["split", 1]
    return _prune_reachable(template)


def pixel_upscale_recipe(backbone: str = "int8", *, reuses_original_audio: bool = True) -> dict:
    """F26 / L17 LTX-2.5 Pixel Spatial Upscaler 2x graph on the requested matched backbone."""
    if backbone not in INGREDIENTS_BACKBONES:
        raise ValueError("Unsupported LTX Pixel 2x backbone.")
    transformer, encoder = INGREDIENTS_BACKBONES[backbone]
    template = _load_template()
    template["model"]["inputs"]["unet_name"] = transformer
    template["encoder"]["inputs"]["clip_name"] = encoder
    template["source"] = {"class_type": "LoadVideo", "inputs": {"file": ""}}
    template["sourceFrames"] = {
        "class_type": "GetVideoComponents",
        "inputs": {"video": ["source", 0]},
    }
    template["ic"] = {
        "class_type": "LTXICLoRALoaderModelOnly",
        "inputs": {
            "model": ["model", 0],
            "lora_name": PIXEL_UPSCALE_ADAPTER,
            "strength_model": 1,
        },
    }
    template["baseReference"] = {
        "class_type": "LTXAddVideoICLoRAGuide",
        "inputs": {
            "positive": ["conditioning", 0],
            "negative": ["conditioning", 1],
            "latent": ["video", 0],
            "vae": ["videoVAE", 0],
            "image": ["sourceFrames", 0],
            "frame_idx": 0,
            "strength": 1,
            "latent_downscale_factor": 2,
            "crop": "disabled",
            "use_tiled_encode": False,
            "tile_size": 256,
            "tile_overlap": 64,
            "use_streaming": False,
            "tile_frames": 97,
        },
    }
    template["baseCFG"] = {
        "class_type": "CFGGuider",
        "inputs": {
            "model": ["ic", 0],
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "cfg": 1,
        },
    }
    template["baseTrim"] = {
        "class_type": "LTXVCropGuides",
        "inputs": {
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "latent": ["split", 0],
        },
    }
    template["av"]["inputs"]["video_latent"] = ["baseReference", 2]
    template["sample"]["inputs"]["guider"] = ["baseCFG", 0]
    template["decodeVideo"]["inputs"]["samples"] = ["baseTrim", 2]
    if reuses_original_audio:
        template["movie"]["inputs"]["audio"] = ["sourceFrames", 1]
    else:
        template["movie"]["inputs"].pop("audio", None)
    return _prune_reachable(template)


def is_ingredients(graph: dict) -> bool:
    return isinstance(graph, dict) and "portrait" in graph and "ic" in graph


def is_pixel_upscale(graph: dict) -> bool:
    return (
        isinstance(graph, dict) and "source" in graph and "sourceFrames" in graph and "ic" in graph
    )


def is_single_stage_draft(graph: dict) -> bool:
    return (
        isinstance(graph, dict)
        and "sample" in graph
        and "split" in graph
        and "upscale" not in graph
        and "refine" not in graph
        and "ic" not in graph
        and "lastGuide" not in graph
    )


def _check_positive_number(value: object, label: str) -> int | float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"Invalid {label}.")
    if not math.isfinite(value) or value <= 0:
        raise ValueError(f"Invalid {label}.")
    return value


def _check_exact_number(value: object, target: float, label: str) -> int | float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"Invalid {label}.")
    if not math.isfinite(value) or float(value) != target:
        raise ValueError(f"Invalid {label}.")
    return value


def _check_unit_number(value: object, label: str) -> int | float:
    return _check_exact_number(value, 1.0, label)


def _validate_ingredients_prompt(text: str) -> None:
    sheet_prefix = "Reference sheet:"
    action_marker = "\nGenerated video:"
    if not text.startswith(sheet_prefix) or action_marker not in text:
        raise ValueError(
            "Ingredients requires Reference sheet and Generated video prompt sections."
        )
    sheet, action = text[len(sheet_prefix) :].split(action_marker, 1)
    if not sheet.strip() or not action.strip():
        raise ValueError("Ingredients prompt sections must both be non-empty.")


def _stage_png_assets(
    keys: dict, expected: dict, input_dir: Path | None, label: str
) -> dict[str, bytes]:
    pictures: dict[str, bytes] = {}
    for node, item in keys.items():
        if not isinstance(item, dict) or set(item) != {"data", "sha256"}:
            raise ValueError(f"The LTX worker takes only inline {label}.")
        if not isinstance(item["data"], str):
            raise ValueError(f"Expected a base64-encoded {label}.")
        data = base64.b64decode(item["data"], validate=True)
        digest = hashlib.sha256(data).hexdigest()
        if not data.startswith(b"\x89PNG\r\n\x1a\n") or digest != item["sha256"]:
            raise ValueError(f"Invalid or changed {label}.")
        name = digest + ".png"
        expected[node]["inputs"]["image"] = name
        pictures[name] = data
    if pictures and input_dir is not None:
        input_dir.mkdir(parents=True, exist_ok=True)
        for name, data in pictures.items():
            (input_dir / name).write_bytes(data)
    return pictures


def ingredients_backbone(graph: dict) -> str:
    unet = graph.get("model", {}).get("inputs", {}).get("unet_name")
    clip = graph.get("encoder", {}).get("inputs", {}).get("clip_name")
    for name, pair in INGREDIENTS_BACKBONES.items():
        if (unet, clip) == pair:
            return name
    raise ValueError(
        "LTX IC-LoRA requires a matched pinned LTX-2.5 BF16 or INT8 backbone; "
        "do not mix precisions or substitute another model."
    )


def _validate_ingredients(payload: dict, input_dir: Path | None = None) -> dict:
    if set(payload) != {"graph", "assets"} or not isinstance(payload["assets"], dict):
        raise ValueError("Ingredients expects one inline approved reference sheet and no adapter.")
    graph, assets = payload["graph"], payload["assets"]
    if set(assets) != {"portrait"}:
        raise ValueError("Ingredients expects exactly the approved portrait sheet asset.")
    if not isinstance(graph, dict):
        raise ValueError("Unexpected nodes in the frozen LTX Ingredients graph.")
    backbone = ingredients_backbone(graph)
    expected = ingredients_recipe(backbone)
    if set(graph) != set(expected):
        raise ValueError("Unexpected nodes in the frozen LTX Ingredients graph.")
    if graph["ic"].get("inputs", {}).get("lora_name") != INGREDIENTS_ADAPTER:
        raise ValueError(
            f"Ingredients requires the pinned 2.5 adapter {INGREDIENTS_ADAPTER}; reject 2.3 weights."
        )

    def field(node: str, key: str, kind: type):
        try:
            value = graph[node]["inputs"][key]
        except (KeyError, TypeError) as error:
            raise ValueError(f"Missing {node}.{key}.") from error
        if type(value) is not kind:
            raise ValueError(f"Invalid {node}.{key}.")
        expected[node]["inputs"][key] = value
        return value

    frames = field("video", "length", int)
    if not INGREDIENTS_MIN_FRAMES <= frames <= 257 or (frames - 1) % 8:
        raise ValueError("Ingredients requires 121 to 257 frames on LTX's 8k+1 grid.")
    expected["audio"]["inputs"]["frames_number"] = frames
    expected["sheetRepeat"]["inputs"]["amount"] = frames
    for axis in ("width", "height"):
        pixels = field("video", axis, int)
        if not 32 <= pixels <= 6208 or pixels % 32:
            raise ValueError("Invalid LTX Ingredients canvas.")
    try:
        ic_strength = _check_positive_number(
            graph["ic"]["inputs"]["strength_model"], "ic.strength_model"
        )
        ref_strength = _check_positive_number(
            graph["baseReference"]["inputs"]["strength"], "baseReference.strength"
        )
        if float(ic_strength) != float(ref_strength):
            raise ValueError("Ingredients adapter and guide strengths must match.")
        downscale = _check_unit_number(
            graph["baseReference"]["inputs"]["latent_downscale_factor"],
            "baseReference.latent_downscale_factor",
        )
        cfg = _check_unit_number(graph["baseCFG"]["inputs"]["cfg"], "baseCFG.cfg")
    except (KeyError, TypeError) as error:
        raise ValueError("Missing LTX Ingredients numeric setting.") from error
    expected["ic"]["inputs"]["strength_model"] = ic_strength
    expected["baseReference"]["inputs"]["strength"] = ref_strength
    expected["baseReference"]["inputs"]["latent_downscale_factor"] = downscale
    expected["baseCFG"]["inputs"]["cfg"] = cfg
    prompt_text = field("prompt", "text", str)
    _validate_ingredients_prompt(prompt_text)
    if not 0 <= field("noise", "noise_seed", int) < 2**63:
        raise ValueError("Invalid LTX Ingredients seed.")
    prefix = field("71", "filename_prefix", str)
    if not re.fullmatch(
        r"ConceptStudio/[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", prefix
    ):
        raise ValueError("Invalid take prefix.")
    _stage_png_assets(assets, expected, None, "Ingredients reference sheet")
    if json.dumps(graph, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError("The frozen LTX Ingredients graph differs from the approved recipe.")
    if input_dir is not None:
        _stage_png_assets(assets, expected, input_dir, "Ingredients reference sheet")
    return graph


def _validate_pixel_upscale(payload: dict, input_dir: Path | None = None) -> dict:
    if set(payload) != {"graph", "assets"} or not isinstance(payload["assets"], dict):
        raise ValueError("Pixel 2x promotion expects one decoded draft source and no adapter.")
    graph, assets = payload["graph"], payload["assets"]
    if set(assets) != {"source"}:
        raise ValueError("Pixel 2x promotion expects exactly the decoded draft source asset.")
    if not isinstance(graph, dict):
        raise ValueError("Unexpected nodes in the frozen LTX Pixel 2x graph.")
    backbone = ingredients_backbone(graph)
    movie_inputs = graph.get("movie", {}).get("inputs", {})
    reuses_audio = isinstance(movie_inputs, dict) and "audio" in movie_inputs
    expected = pixel_upscale_recipe(backbone, reuses_original_audio=reuses_audio)
    if set(graph) != set(expected):
        raise ValueError("Unexpected nodes in the frozen LTX Pixel 2x graph.")
    if graph["ic"].get("inputs", {}).get("lora_name") != PIXEL_UPSCALE_ADAPTER:
        raise ValueError(f"Pixel 2x promotion requires the pinned adapter {PIXEL_UPSCALE_ADAPTER}.")

    def field(node: str, key: str, kind: type):
        try:
            value = graph[node]["inputs"][key]
        except (KeyError, TypeError) as error:
            raise ValueError(f"Missing {node}.{key}.") from error
        if type(value) is not kind:
            raise ValueError(f"Invalid {node}.{key}.")
        expected[node]["inputs"][key] = value
        return value

    frames = field("video", "length", int)
    if not 9 <= frames <= 257 or (frames - 1) % 8:
        raise ValueError("Invalid LTX Pixel 2x frame count.")
    expected["audio"]["inputs"]["frames_number"] = frames
    for axis in ("width", "height"):
        pixels = field("video", axis, int)
        # Target doubles a positive multiple-of-32 draft canvas once, so target sides must be multiples of 64.
        if not 64 <= pixels <= 6208 or pixels % 64:
            raise ValueError("Invalid LTX Pixel 2x target canvas.")
    try:
        ic_strength = _check_unit_number(
            graph["ic"]["inputs"]["strength_model"], "ic.strength_model"
        )
        ref_strength = _check_unit_number(
            graph["baseReference"]["inputs"]["strength"], "baseReference.strength"
        )
        downscale = _check_exact_number(
            graph["baseReference"]["inputs"]["latent_downscale_factor"],
            2.0,
            "baseReference.latent_downscale_factor",
        )
        cfg = _check_unit_number(graph["baseCFG"]["inputs"]["cfg"], "baseCFG.cfg")
    except (KeyError, TypeError) as error:
        raise ValueError("Missing LTX Pixel 2x numeric setting.") from error
    expected["ic"]["inputs"]["strength_model"] = ic_strength
    expected["baseReference"]["inputs"]["strength"] = ref_strength
    expected["baseReference"]["inputs"]["latent_downscale_factor"] = downscale
    expected["baseCFG"]["inputs"]["cfg"] = cfg
    if (
        not field("prompt", "text", str).strip()
        or not 0 <= field("noise", "noise_seed", int) < 2**63
    ):
        raise ValueError("Invalid LTX Pixel 2x prompt or seed.")
    prefix = field("71", "filename_prefix", str)
    if not re.fullmatch(
        r"ConceptStudio/[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", prefix
    ):
        raise ValueError("Invalid take prefix.")
    source_name = field("source", "file", str)
    if not re.fullmatch(r"[0-9a-f]{64}\.(mp4|mov)", source_name):
        raise ValueError("Expected a digest-named draft movie (.mp4 or .mov).")
    asset = assets["source"]
    if not isinstance(asset, dict):
        raise ValueError("Invalid draft source asset.")
    digest = asset.get("sha256")
    if not isinstance(digest, str) or not worker.SHA256.fullmatch(digest):
        raise ValueError("Invalid draft source digest.")
    if source_name.split(".", 1)[0] != digest:
        raise ValueError("Draft source filename does not match its digest.")
    has_data, has_url = "data" in asset, "url" in asset
    if has_data == has_url:
        raise ValueError("Supply inline draft movie bytes or one pinned source URL.")
    inline_bytes: bytes | None = None
    if has_data:
        if set(asset) not in ({"data", "sha256"}, {"data", "sha256", "bytes"}):
            raise ValueError("Unexpected fields in inline draft source.")
        if not isinstance(asset["data"], str):
            raise ValueError("Expected base64-encoded draft movie bytes.")
        inline_bytes = base64.b64decode(asset["data"], validate=True)
        if not inline_bytes or hashlib.sha256(inline_bytes).hexdigest() != digest:
            raise ValueError("Invalid or changed inline draft movie.")
        if "bytes" in asset and (
            type(asset["bytes"]) is not int or asset["bytes"] != len(inline_bytes)
        ):
            raise ValueError("Draft movie byte count mismatch.")
    else:
        if (
            set(asset) != {"url", "sha256", "bytes"}
            or type(asset["bytes"]) is not int
            or asset["bytes"] <= 0
        ):
            raise ValueError("Pinned draft movie URL requires a positive byte count.")
        url = asset["url"]
        if not isinstance(url, str):
            raise ValueError("Expected an HTTPS draft movie URL.")
        parsed = worker.urlsplit(url)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.port:
            raise ValueError("Expected an HTTPS draft movie URL.")
        if parsed.hostname == "huggingface.co":
            if (
                parsed.query
                or parsed.fragment
                or not re.fullmatch(
                    r"/(?:datasets/)?[\w.-]+/[\w.-]+/resolve/[0-9a-f]{40}/.+", parsed.path
                )
            ):
                raise ValueError("Pin the Hub draft movie to its commit.")
        elif parsed.hostname != os.getenv("RENDER_ASSET_HOST"):
            raise ValueError("Configure RENDER_ASSET_HOST for signed object URLs.")
    if json.dumps(graph, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError("The frozen LTX Pixel 2x graph differs from the approved recipe.")
    if inline_bytes is not None and input_dir is not None:
        input_dir.mkdir(parents=True, exist_ok=True)
        (input_dir / source_name).write_bytes(inline_bytes)
    return graph


def validate(payload: dict, input_dir: Path | None = None) -> dict:
    if isinstance(payload, dict) and is_ingredients(payload.get("graph", {})):
        return _validate_ingredients(payload, input_dir)
    if isinstance(payload, dict) and is_pixel_upscale(payload.get("graph", {})):
        return _validate_pixel_upscale(payload, input_dir)
    if set(payload) not in ({"graph", "assets"}, {"graph", "assets", "adapter"}) or not isinstance(
        payload["assets"], dict
    ):
        raise ValueError("Expected a frozen LTX clip with inline keys and at most one adapter.")
    graph, keys = payload["graph"], payload["assets"]
    single_stage = is_single_stage_draft(graph)
    if single_stage:
        if set(keys) not in (set(), {"88"}):
            raise ValueError("Single-stage LTX draft cannot use a last keyframe.")
        expected = draft_recipe(len(keys))
    else:
        if set(keys) not in (set(), {"88"}, {"88", "90"}):
            raise ValueError("Only first or first and last LTX keys are supported.")
        expected = recipe(len(keys))
    if "adapter" in payload:
        asset = payload["adapter"]
        if not (
            isinstance(asset, dict)
            and set(asset) == {"url", "sha256", "bytes"}
            and type(asset["bytes"]) is int
            and asset["bytes"] > 0
            and isinstance(asset["sha256"], str)
            and worker.SHA256.fullmatch(asset["sha256"])
            and isinstance(asset["url"], str)
            and re.fullmatch(
                r"https://huggingface[.]co/[\w.-]+/[\w.-]+/resolve/[0-9a-f]{40}/[^?#]+[.]safetensors",
                asset["url"],
                re.IGNORECASE,
            )
        ):
            raise ValueError("Expected one digest-pinned LTX model from a Hub commit.")
        try:
            strength = graph["adapter0"]["inputs"]["strength_model"]
        except (KeyError, TypeError) as error:
            raise ValueError("Missing LTX identity adapter.") from error
        if type(strength) not in (int, float) or not math.isfinite(strength) or strength < 0:
            raise ValueError("Invalid LTX identity strength.")
        expected["adapter0"] = {
            "class_type": "LoraLoaderModelOnly",
            "inputs": {
                "model": ["model", 0],
                "lora_name": "conceptstudio/" + asset["sha256"] + ".safetensors",
                "strength_model": strength,
            },
        }
        expected["guider"]["inputs"]["model"] = ["adapter0", 0]
    if not isinstance(graph, dict) or set(graph) != set(expected):
        raise ValueError("Unexpected nodes in the frozen LTX clip.")

    def field(node: str, key: str, kind: type):
        try:
            value = graph[node]["inputs"][key]
        except (KeyError, TypeError) as error:
            raise ValueError(f"Missing {node}.{key}.") from error
        if type(value) is not kind:
            raise ValueError(f"Invalid {node}.{key}.")
        expected[node]["inputs"][key] = value
        return value

    frames = field("video", "length", int)
    if not 9 <= frames <= 257 or (frames - 1) % 8:
        raise ValueError("Invalid LTX frame count.")
    expected["audio"]["inputs"]["frames_number"] = frames
    # ShotFrame caps the longest full-size preset at 16 MP in 1536:640, rounded to 64.
    for axis in ("width", "height"):
        pixels = field("video", axis, int)
        max_side = 6208 if (len(keys) == 2 or single_stage) else 3104
        if not 32 <= pixels <= max_side or pixels % 32:
            raise ValueError("Invalid LTX base canvas.")
        if len(keys) == 2:
            for node in ("resizeFirst", "resizeLast"):
                expected[node]["inputs"]["resize_type." + axis] = pixels
    pictures = _stage_png_assets(keys, expected, None, "LTX key")
    if (
        not field("prompt", "text", str).strip()
        or not 0 <= field("noise", "noise_seed", int) < 2**63
    ):
        raise ValueError("Invalid LTX prompt or seed.")
    prefix = field("71", "filename_prefix", str)
    if not re.fullmatch(
        r"ConceptStudio/[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", prefix
    ):
        raise ValueError("Invalid take prefix.")
    # Exact JSON comparison also separates boolean flags from integer socket indices.
    if json.dumps(graph, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError("The frozen LTX graph differs from the approved recipe.")
    if pictures and input_dir is not None:
        input_dir.mkdir(parents=True, exist_ok=True)
        for name, data in pictures.items():
            (input_dir / name).write_bytes(data)
    return graph


def _parse_weight_rows(groups: set[str]) -> list[tuple[str, str, str, str, str]]:
    entries: list[tuple[str, str, str, str, str]] = []
    seen: dict[str, tuple[str, str, str, str]] = {}
    for row in WEIGHTS.read_text().splitlines():
        if not row or row.startswith("#"):
            continue
        group, name, digest, url = row.split("|")
        if group not in groups:
            continue
        repo, location = url.split("/resolve/", 1)
        revision, remote = location.split("/", 1)
        local_path = Path(name)
        remote_path = Path(remote)
        if (
            not re.fullmatch("[0-9a-f]{40}", revision)
            or not worker.SHA256.fullmatch(digest)
            or local_path.is_absolute()
            or ".." in local_path.parts
            or remote_path.is_absolute()
            or ".." in remote_path.parts
            or (group == "ltx" and remote != name)
            or (remote != name and name != f"loras/{remote}")
        ):
            raise ValueError("Invalid LTX inventory.")
        value = (repo, revision, remote, digest)
        if name in seen:
            if seen[name] != value:
                raise ValueError("Conflicting LTX inventory pin.")
            continue
        seen[name] = value
        entries.append((name, repo, revision, remote, digest))
    return entries


def inventory() -> tuple[Path, dict[str, str]]:
    entries = _parse_weight_rows({"ltx"})
    pins = {(repo, revision) for _, repo, revision, _, _ in entries}
    files = {name: digest for name, _, _, _, digest in entries}
    graph = recipe()
    required = {
        "diffusion_models/" + graph["model"]["inputs"]["unet_name"],
        "text_encoders/" + graph["encoder"]["inputs"]["clip_name"],
        "latent_upscale_models/" + graph["upscaler"]["inputs"]["model_name"],
        "vae/" + graph["videoVAE"]["inputs"]["vae_name"],
        "vae/" + graph["audioVAE"]["inputs"]["vae_name"],
    }
    if len(pins) != 1 or files.keys() != required:
        raise ValueError("Expected one pinned LTX repository and the five recipe weights.")
    repo, revision = pins.pop()
    if os.environ.get("RENDER_REVISION", revision) != revision:
        raise ValueError("Wrong LTX revision for this worker.")
    return worker.CACHE / ("models--" + repo.replace("/", "--")) / "snapshots" / revision, files


def _ic_inventory(
    backbone: str, adapter_group: str, graph: dict, rev_env: str, label: str
) -> list[tuple[Path, str, str]]:
    backbone_group = "ltx-bf16" if backbone == "bf16" else "ltx"
    entries = _parse_weight_rows({backbone_group, adapter_group})
    required = {
        "diffusion_models/" + graph["model"]["inputs"]["unet_name"],
        "text_encoders/" + graph["encoder"]["inputs"]["clip_name"],
        "vae/" + graph["videoVAE"]["inputs"]["vae_name"],
        "vae/" + graph["audioVAE"]["inputs"]["vae_name"],
        "loras/" + graph["ic"]["inputs"]["lora_name"],
    }
    by_name = {
        name: (repo, revision, remote, digest)
        for name, repo, revision, remote, digest in entries
        if name in required
    }
    if by_name.keys() != required:
        raise ValueError(
            f"Expected pinned {backbone.upper()} LTX-2.5 backbone and {label} weights."
        )
    backbone_revs = {
        revision
        for name, (repo, revision, _, _) in by_name.items()
        if not name.startswith("loras/")
    }
    adapter_revs = {
        revision for name, (repo, revision, _, _) in by_name.items() if name.startswith("loras/")
    }
    if len(backbone_revs) != 1 or len(adapter_revs) != 1:
        raise ValueError(f"Expected one backbone revision and one {label} adapter revision.")
    backbone_rev = backbone_revs.pop()
    adapter_rev = adapter_revs.pop()
    if os.environ.get("RENDER_REVISION", backbone_rev) != backbone_rev:
        raise ValueError("Wrong LTX revision for this worker.")
    if os.environ.get(rev_env, adapter_rev) != adapter_rev:
        raise ValueError(f"Wrong LTX {label} revision for this worker.")
    resolved: list[tuple[Path, str, str]] = []
    for name, (repo, revision, remote, digest) in sorted(by_name.items()):
        snapshot = worker.CACHE / ("models--" + repo.replace("/", "--")) / "snapshots" / revision
        resolved.append((snapshot / remote, name, digest))
    return resolved


def ingredients_inventory(backbone: str = "bf16") -> list[tuple[Path, str, str]]:
    """Resolve the exact requested BF16 or INT8 backbone and Ingredients 2.5 adapter."""
    return _ic_inventory(
        backbone,
        "ltx-ingredients",
        ingredients_recipe(backbone),
        "RENDER_INGREDIENTS_REVISION",
        "Ingredients",
    )


def pixel_upscale_inventory(backbone: str = "int8") -> list[tuple[Path, str, str]]:
    """Resolve the exact requested INT8 or BF16 backbone and Pixel Spatial Upscaler 2x adapter."""
    return _ic_inventory(
        backbone,
        "ltx-pixel-upscale",
        pixel_upscale_recipe(backbone),
        "RENDER_PIXEL_UPSCALE_REVISION",
        "Pixel 2x",
    )


def draft_inventory() -> list[tuple[Path, str, str]]:
    """Single-stage draft needs only the four INT8/VAE weights (no latent spatial upscaler)."""
    snapshot, files = inventory()
    graph = draft_recipe()
    required = {
        "diffusion_models/" + graph["model"]["inputs"]["unet_name"],
        "text_encoders/" + graph["encoder"]["inputs"]["clip_name"],
        "vae/" + graph["videoVAE"]["inputs"]["vae_name"],
        "vae/" + graph["audioVAE"]["inputs"]["vae_name"],
    }
    return [(snapshot / name, name, files[name]) for name in sorted(required)]


def _link_verified_entries(
    entries: list[tuple[Path, str, str]], root: Path, deadline: float
) -> None:
    for source, name, digest in entries:
        if not source.is_file() or not source.stat().st_size:
            raise ValueError(f"Missing LTX weight {name}.")
        blob = source.resolve()
        if blob.parent.name == "blobs" and worker.SHA256.fullmatch(blob.name):
            actual = blob.name
        else:
            checksum = hashlib.sha256()
            with source.open("rb") as handle:
                for block in iter(lambda: handle.read(4 * 1024 * 1024), b""):
                    if time.monotonic() >= deadline:
                        raise TimeoutError("LTX staging timed out.")
                    checksum.update(block)
            actual = checksum.hexdigest()
        if actual != digest:
            raise ValueError(f"Wrong LTX digest for {name}.")
        target = root / "models" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.symlink_to(source)


def link_weights(
    root: Path,
    deadline: float,
    *,
    ingredients: str | None = None,
    pixel_upscale: str | None = None,
    draft: bool = False,
) -> None:
    if ingredients is not None:
        _link_verified_entries(ingredients_inventory(ingredients), root, deadline)
        return
    if pixel_upscale is not None:
        _link_verified_entries(pixel_upscale_inventory(pixel_upscale), root, deadline)
        return
    if draft:
        _link_verified_entries(draft_inventory(), root, deadline)
        return
    snapshot, files = inventory()
    _link_verified_entries(
        [(snapshot / name, name, digest) for name, digest in files.items()], root, deadline
    )


def check_movie(movie: Path, root: Path, graph: dict, deadline: float) -> str | None:
    prefix = graph["71"]["inputs"]["filename_prefix"]
    relative = movie.relative_to((root / "output").resolve()).as_posix()
    if not re.fullmatch(re.escape(prefix) + r"_\d+_?\.mp4", relative):
        raise ValueError("Unexpected LTX take filename.")
    expect_audio = "audio" in graph["movie"]["inputs"]
    try:
        return probe_movie(
            movie,
            graph["video"]["inputs"],
            2 if "upscale" in graph else 1,
            deadline,
            expect_audio=expect_audio,
        )
    except (
        OSError,
        subprocess.SubprocessError,
        ValueError,
        KeyError,
        TypeError,
        ZeroDivisionError,
    ):
        return "Could not verify the LTX movie. Check the picture and sound before using this take."


def probe_movie(
    movie: Path, size: dict, scale: int, deadline: float, *, expect_audio: bool = True
) -> str | None:
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-show_streams", "-of", "json", str(movie)],
        capture_output=True,
        check=True,
        timeout=max(0, deadline - time.monotonic()),
    )
    streams = json.loads(result.stdout)["streams"]
    videos = [s for s in streams if s["codec_type"] == "video"]
    audio = [s for s in streams if s["codec_type"] == "audio"]
    # Comfy LTX AudioVAE rounds to 25 latents/s and drops three causal 10 ms hops.
    # Accept that end through the picture end, allowing a frame for muxer padding.
    picture = Fraction(size["length"], 24)
    native = Fraction(round(picture * 25) * 4 - 3, 100)
    audio_ok = (
        len(audio) == 1 and native <= Fraction(audio[0]["duration"]) <= picture + Fraction(1, 24)
        if expect_audio
        else len(audio) == 0
    )
    if (
        len(videos) != 1
        or not audio_ok
        or int(videos[0]["nb_frames"]) != size["length"]
        or Fraction(videos[0]["avg_frame_rate"]) != 24
        or videos[0]["width"] != size["width"] * scale
        or videos[0]["height"] != size["height"] * scale
    ):
        return "The LTX picture or sound differs from the requested take. Review before use."
    return None


def handler(job: dict) -> Iterator[dict]:
    start = time.monotonic()
    deadline = start + int(os.environ["RENDER_TIMEOUT_SECONDS"])
    with tempfile.TemporaryDirectory(prefix="ltx-") as scratch:
        root = Path(scratch)
        graph = validate(job["input"], root / "input")
        yield {"phase": "staging"}
        if is_ingredients(graph):
            link_weights(root, deadline, ingredients=ingredients_backbone(graph))
        elif is_pixel_upscale(graph):
            link_weights(root, deadline, pixel_upscale=ingredients_backbone(graph))
            source_asset = job["input"]["assets"]["source"]
            if "url" in source_asset:
                target = root / "input" / graph["source"]["inputs"]["file"]
                target.parent.mkdir(parents=True, exist_ok=True)
                worker.fetch(source_asset, target)
                worker.verify(target, source_asset["sha256"], source_asset["bytes"])
        elif is_single_stage_draft(graph):
            link_weights(root, deadline, draft=True)
        else:
            link_weights(root, deadline)
        if "adapter" in job["input"]:
            asset = job["input"]["adapter"]
            target = root / "models/loras" / graph["adapter0"]["inputs"]["lora_name"]
            target.parent.mkdir(parents=True, exist_ok=True)
            worker.fetch(asset, target)
            worker.verify(target, asset["sha256"], asset["bytes"])
        staged = time.monotonic()
        if staged >= deadline:
            raise TimeoutError("LTX staging timed out.")
        yield {"phase": "rendering", "bundles": []}
        movie = worker.render(graph, root, deadline=deadline)
        warning = check_movie(movie, root, graph, deadline)
        rendered = time.monotonic()
        for event in worker.stream(movie):
            if warning and "files" in event:
                event["warning"] = warning
            yield event
        yield {
            "stats": {
                "stage_s": staged - start,
                "render_s": rendered - staged,
                "stream_s": time.monotonic() - rendered,
            }
        }


if __name__ == "__main__":
    import runpod  # ty: ignore  # Installed in the dedicated worker venv.

    if args.check:
        inventory()
        draft_inventory()
        ingredients_inventory("bf16")
        ingredients_inventory("int8")
        pixel_upscale_inventory("int8")
        pixel_upscale_inventory("bf16")
        assert recipe()["71"]["class_type"] == "SaveVideo"
        assert "upscale" not in draft_recipe()
        assert ingredients_recipe("bf16")["ic"]["class_type"] == "LTXICLoRALoaderModelOnly"
        assert pixel_upscale_recipe("int8")["source"]["class_type"] == "LoadVideo"
        print("LTX worker ready", runpod.__version__)
    else:
        runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
