"""Generate or edit one or four H3 Image stills on an isolated RunPod queue."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import os
import re
import sys
import tempfile
import time
import zlib
from collections.abc import Iterator, Sequence
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

# The shared base image probes every script under python -I without siblings or the SDK.
if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="still_serverless.py", description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="verify the fixed H3 Image graph contract and runpod SDK without a GPU",
    )
    args = parser.parse_args()
else:
    args = None

import render_serverless as worker

DEFAULT_REPO = "RationallyPrime/Minimax-H3-Image-Serverless"
CHECKPOINT = "minimax_h3_image_pruned_int8_convrot.safetensors"
ENCODER = "qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors"
DECODER = "vae/minimax_h3_image_vae_fp16.safetensors"
STEPS = 6
IMAGE_URL = (
    "https://huggingface.co/Comfy-Org/MiniMax-H3-Image/resolve/"
    "bacff39403ac8e4a4cb6e34d5a130455b3da3bf2/"
)
IMAGE_RELEASE = [
    (
        "diffusion_models/minimax_h3_image_pruned_int8_convrot.safetensors",
        20979314802,
        "83eb140f1ff95c068f8a6886e6d3f3d0d4ab2e07bb2fe6d2ef992a51146ee622",
    ),
    (
        "vae/minimax_h3_image_vae_fp16.safetensors",
        1168505312,
        "d80e9c2e5cfc9844869961ff5a58c9a9e52182df6bfb30b26018dd7f348721af",
    ),
]
OUTPUT_NODE = "save"

REPO_RE = re.compile(r"[\w.-]+/[\w.-]+")
REVISION_RE = re.compile(r"[0-9a-f]{40}")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
PREFIX_RE = re.compile(
    r"still-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
)
EDIT_NAME_RE = re.compile(r"[0-9a-f]{64}\.png")
REFPACK_NAME_RE = re.compile(r"conceptstudio/[0-9a-f]{64}\.references\.safetensors")
ADAPTER_NAME_RE = re.compile(r"conceptstudio/[0-9a-f]{64}\.safetensors")
# The LoRA pairs ComfyUI's loader reads. HubImportedAdapter.pairSuffixes is the Mac's copy.
LORA_PAIRS = [
    (".lora_A.weight", ".lora_B.weight"),
    (".lora_down.weight", ".lora_up.weight"),
    ("_lora.down.weight", "_lora.up.weight"),
    (".lora.down.weight", ".lora.up.weight"),
    (".lora_A", ".lora_B"),
    (".lora_linear_layer.down.weight", ".lora_linear_layer.up.weight"),
    (".lora_A.default.weight", ".lora_B.default.weight"),
]


def snapshot() -> Path:
    repo = os.getenv("STILL_MODEL_REPO", DEFAULT_REPO)
    if not REPO_RE.fullmatch(repo):
        raise ValueError("STILL_MODEL_REPO must be owner/name.")
    revision = os.getenv("RENDER_REVISION", "")
    if not REVISION_RE.fullmatch(revision):
        raise ValueError("RENDER_REVISION must be a 40-character Hub commit SHA.")
    return worker.CACHE / ("models--" + repo.replace("/", "--")) / "snapshots" / revision


def link_models(cache: Path, models: Path, store: Path | None = None) -> None:
    """Link the three pinned H3 Image weights from the verified snapshot without hashing on GPU time."""
    if not (cache / "inventory.json").is_file():
        raise ValueError(f"Missing still cache inventory at {cache}. Check the model reference.")
    inventory = (cache / "inventory.json").read_bytes()
    pin = os.getenv("RENDER_INVENTORY_SHA256", "")
    if not SHA256_RE.fullmatch(pin) or cache != snapshot():
        raise ValueError("Mounted inventory differs from the release.")
    if hashlib.sha256(inventory).hexdigest() != pin:
        raise ValueError("Mounted inventory differs from the release.")

    entries: dict[str, dict[str, Any]] = {}
    for entry in json.loads(inventory):
        name = Path(entry["path"])
        if name.is_absolute() or ".." in name.parts or name.suffix != ".safetensors":
            raise ValueError("Invalid model path in still cache inventory.")
        digest = entry.get("sha256")
        size = entry.get("bytes")
        if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
            raise ValueError("Invalid model digest in still cache inventory.")
        if type(size) is not int or size <= 0:
            raise ValueError("Invalid model byte count in still cache inventory.")
        entries[name.as_posix()] = entry

    if os.getenv("STILL_MODEL_REPO") == "RationallyPrime/h3-native-qwen-encoder-nvfp4":
        encoder = f"text_encoders/{ENCODER}"
        if encoder not in entries or store is None:
            raise ValueError("Missing H3 Image encoder snapshot or model storage.")
        worker.link_weight(
            cache / encoder, models / encoder, entries[encoder]["sha256"], entries[encoder]["bytes"]
        )
        # stage_inputs evicts unused job inputs. Keep immutable models outside its eviction set.
        store = store / "weights"
        store.mkdir(exist_ok=True)
        for name, size, digest in IMAGE_RELEASE:
            target = models / ("vae/" + name if name == DECODER else name)
            pinned = store / digest
            if not pinned.exists():
                asset = {"url": IMAGE_URL + name, "sha256": digest, "bytes": size}
                for attempt in range(2):
                    try:
                        worker.download(asset, store)
                        break
                    except ValueError as error:
                        if attempt or not str(error).startswith("Could not read the frozen input"):
                            raise
                        time.sleep(2)
            worker.link_weight(pinned, target, digest, size)
        return

    vae_source = (
        f"vae/{DECODER}" if f"vae/{DECODER}" in entries else DECODER if DECODER in entries else None
    )
    required = [
        (f"diffusion_models/{CHECKPOINT}", models / "diffusion_models" / CHECKPOINT),
        (f"text_encoders/{ENCODER}", models / "text_encoders" / ENCODER),
        # H3ImageGraph.decoder is "vae/minimax_h3_image_vae_fp16.safetensors" relative to models/vae/.
        (vae_source, models / "vae" / DECODER),
    ]
    for source_rel, target in required:
        if source_rel is None or source_rel not in entries:
            raise ValueError("An H3 Image weight is absent from this endpoint's cache.")
        entry = entries[source_rel]
        worker.link_weight(cache / source_rel, target, entry["sha256"], entry["bytes"])


def _validate_size(width: Any, height: Any) -> tuple[int, int]:
    if (
        type(width) is not int
        or type(height) is not int
        or not (64 <= width <= 16384 and 64 <= height <= 16384)
        or width % 32 != 0
        or height % 32 != 0
    ):
        raise ValueError("Use H3 Image dimensions from 64 to 16384 pixels in steps of 32.")
    return width, height


def _validate_seeds(seeds: Any) -> list[int]:
    if (
        not isinstance(seeds, list)
        or len(seeds) not in (1, 4)
        or any(type(seed) is not int or seed < 0 for seed in seeds)
        or len(set(seeds)) != len(seeds)
    ):
        raise ValueError("Choose one seed or four different non-negative seeds for H3 Image.")
    return list(seeds)


def build_graph(
    *,
    prompt: str,
    width: int,
    height: int,
    seeds: list[int],
    source_kind: str,
    source_name: str | None,
    prefix: str,
    adapters: Sequence[tuple[str, float]] = (),
) -> dict[str, Any]:
    """Build the exact approved H3ImageGraph matching app/Sources/ConceptStudio/Production/H3ImageGraph.swift."""
    if not isinstance(prompt, str) or not prompt.strip():
        raise ValueError("Describe the picture or the change you want.")
    _validate_size(width, height)
    _validate_seeds(seeds)
    if not isinstance(prefix, str) or not PREFIX_RE.fullmatch(prefix):
        raise ValueError("Expected the app's still-<UUID> filename prefix.")

    def node(kind: str, inputs: dict[str, Any]) -> dict[str, Any]:
        return {"class_type": kind, "inputs": inputs}

    graph: dict[str, Any] = {
        "model": node("UNETLoader", {"unet_name": CHECKPOINT, "weight_dtype": "default"}),
        "clip": node("CLIPLoader", {"clip_name": ENCODER, "type": "minimax", "device": "default"}),
        "vae": node("VAELoader", {"vae_name": DECODER}),
        "zero": node("ConditioningZeroOut", {"conditioning": ["positive", 0]}),
    }
    pos_inputs: dict[str, Any] = {
        "clip": ["clip", 0],
        "prompt": prompt,
        "width": width,
        "height": height,
    }
    if source_kind == "references":
        if not isinstance(source_name, str) or not REFPACK_NAME_RE.fullmatch(source_name):
            raise ValueError("Expected a staged still-only RefPack scene path.")
        pos_inputs["references"] = source_name
        graph["positive"] = node("H3ForgeRefPackImageConditioning", pos_inputs)
    elif source_kind == "edit":
        if not isinstance(source_name, str) or not EDIT_NAME_RE.fullmatch(source_name):
            raise ValueError("Expected a digest-named PNG original picture.")
        graph["original"] = node("LoadImage", {"image": source_name})
        pos_inputs["vae"] = ["vae", 0]
        pos_inputs["images.image_1"] = ["original", 0]
        graph["positive"] = node("MiniMaxH3ImageConditioning", pos_inputs)
    elif source_kind == "text":
        if source_name is not None:
            raise ValueError("Text-only H3 Image stills accept no source file.")
        graph["positive"] = node("MiniMaxH3ImageConditioning", pos_inputs)
    else:
        raise ValueError("Unsupported H3 Image source kind.")

    model = "model"
    for index, (name, strength) in enumerate(adapters):
        if not isinstance(name, str) or not ADAPTER_NAME_RE.fullmatch(name):
            raise ValueError("Expected a digest-named H3 Image adapter.")
        if (
            type(strength) not in (int, float)
            or not math.isfinite(strength)
            or not 0 <= strength <= 100
        ):
            raise ValueError("Choose an adapter strength from 0 to 100.")
        graph[f"adapter{index}"] = node(
            "LoraLoaderModelOnly",
            {"model": [model, 0], "lora_name": name, "strength_model": strength},
        )
        model = f"adapter{index}"

    batch: dict[str, Any] = {}
    for index, seed in enumerate(seeds):
        sampler = f"sample{index}"
        image = f"decode{index}"
        graph[sampler] = node(
            "KSampler",
            {
                "model": [model, 0],
                "seed": seed,
                "steps": STEPS,
                "cfg": 1,
                "sampler_name": "euler",
                "scheduler": "simple",
                "denoise": 1,
                "positive": ["positive", 0],
                "negative": ["zero", 0],
                "latent_image": ["positive", 1],
            },
        )
        graph[image] = node("VAEDecode", {"samples": [sampler, 0], "vae": ["vae", 0]})
        batch[f"images.image{index}"] = [image, 0]
    if len(seeds) > 1:
        graph["batch"] = node("BatchImagesNode", batch)
    graph[OUTPUT_NODE] = node(
        "SaveImage",
        {
            "images": ["decode0" if len(seeds) == 1 else "batch", 0],
            "filename_prefix": prefix,
        },
    )
    return graph


def _normalize_float_ints(value: Any) -> Any:
    """Normalize JSON integral floats (such as cfg=1.0 or denoise=1.0) without accepting floats for ints."""
    if isinstance(value, dict):
        return {k: _normalize_float_ints(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_normalize_float_ints(v) for v in value]
    if type(value) is float and value.is_integer():
        return int(value)
    return value


def validate_graph(graph: Any) -> dict[str, Any]:
    """Strictly verify graph matches the exact approved H3ImageGraph for 1 or 4 stills."""
    if not isinstance(graph, dict):
        raise ValueError("Expected an H3 Image graph object.")
    try:
        positive = graph["positive"]
        pos_class = positive["class_type"]
        pos_inputs = positive["inputs"]
        prompt = pos_inputs["prompt"]
        width, height = _validate_size(pos_inputs["width"], pos_inputs["height"])
        save_inputs = graph[OUTPUT_NODE]["inputs"]
        prefix = save_inputs["filename_prefix"]
    except (KeyError, TypeError) as error:
        raise ValueError("Incomplete H3 Image graph.") from error

    count = 4 if "batch" in graph else 1
    seeds: list[int] = []
    for index in range(count):
        sampler_key = f"sample{index}"
        if sampler_key not in graph or not isinstance(graph[sampler_key], dict):
            raise ValueError("Incomplete H3 Image sampler nodes.")
        s_inputs = graph[sampler_key].get("inputs")
        if not isinstance(s_inputs, dict):
            raise ValueError("Incomplete H3 Image sampler inputs.")
        if type(s_inputs.get("steps")) is not int:
            raise ValueError("H3 Image steps must be an integer.")
        seeds.append(s_inputs.get("seed"))
    seeds = _validate_seeds(seeds)

    if pos_class == "H3ForgeRefPackImageConditioning":
        source_kind = "references"
        source_name = pos_inputs.get("references")
    elif pos_class == "MiniMaxH3ImageConditioning" and "original" in graph:
        source_kind = "edit"
        orig = graph["original"]
        source_name = orig.get("inputs", {}).get("image") if isinstance(orig, dict) else None
    elif pos_class == "MiniMaxH3ImageConditioning":
        source_kind = "text"
        source_name = None
    else:
        raise ValueError("Unsupported H3 Image conditioning node.")

    adapters: list[tuple[str, float]] = []
    while f"adapter{len(adapters)}" in graph:
        try:
            chosen = graph[f"adapter{len(adapters)}"]["inputs"]
            adapters.append((chosen["lora_name"], chosen["strength_model"]))
        except (KeyError, TypeError) as error:
            raise ValueError("Incomplete H3 Image adapter node.") from error

    expected = build_graph(
        prompt=prompt,
        width=width,
        height=height,
        seeds=seeds,
        source_kind=source_kind,
        source_name=source_name,
        prefix=prefix,
        adapters=adapters,
    )
    if _normalize_float_ints(graph) != _normalize_float_ints(expected):
        raise ValueError("Expected only the app's approved H3ImageGraph.")

    return {
        "graph": expected,
        "source_kind": source_kind,
        "source_name": source_name,
        "adapters": sorted({name for name, _ in adapters}),
        "width": width,
        "height": height,
        "seeds": seeds,
        "prefix": prefix,
    }


def check_png_dimensions(path: Path, width: int, height: int, *, label: str) -> None:
    """Verify a PNG file has a valid signature, IHDR CRC32, and exact expected dimensions."""
    header = path.read_bytes()[:33]
    if len(header) < 33 or header[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{label} is not a valid PNG.")
    length = int.from_bytes(header[8:12], "big")
    chunk_type = header[12:16]
    chunk_data = header[16:29]
    crc = int.from_bytes(header[29:33], "big")
    if length != 13 or chunk_type != b"IHDR":
        raise ValueError(f"{label} has an invalid PNG header.")
    if (zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF) != crc:
        raise ValueError(f"{label} failed its PNG header checksum.")
    actual_w = int.from_bytes(chunk_data[0:4], "big")
    actual_h = int.from_bytes(chunk_data[4:8], "big")
    if actual_w != width or actual_h != height:
        raise ValueError(
            f"{label} dimensions {actual_w}x{actual_h} do not match requested {width}x{height}."
        )


def _adapter_downloads(names: list[str], assets: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Accept each adapter only as a pinned file whose digest is its staged name."""
    needed = {}
    for name in names:
        asset = assets[name]
        digest = Path(name).stem
        if not isinstance(asset, dict) or set(asset) != {"url", "sha256", "bytes"}:
            raise ValueError("Supply each H3 Image adapter as one pinned file.")
        if asset["sha256"] != digest or type(asset["bytes"]) is not int or asset["bytes"] <= 0:
            raise ValueError("Invalid H3 Image adapter digest or byte count.")
        needed[digest] = asset
    return needed


def _tensor_shapes(path: Path) -> tuple[dict[str, list[int]], dict[str, str]]:
    with path.open("rb") as file:
        header, _ = worker.read_header(file)
    metadata = header.pop("__metadata__", None) or {}
    return {name: tensor["shape"] for name, tensor in header.items()}, metadata


def check_adapter(path: Path, checkpoint: Path) -> None:
    """Refuse an adapter unless every tensor lands on the mounted model.

    ComfyUI logs a tensor it can't place and renders without it, so a mismatched adapter would
    otherwise change half of a picture, or nothing, without an error.
    """
    tensors, metadata = _tensor_shapes(path)
    base = metadata.get("ss_base_model_version", "")
    if base and "h3image" not in re.sub(r"[^a-z0-9]", "", base.lower()):
        raise ValueError(f"This adapter was trained on {base}, not H3 Image.")

    model, model_metadata = _tensor_shapes(checkpoint)
    config = json.loads(model_metadata.get("config", "{}"))
    heads = config.get("transformer", {}).get("pdd_steps", 1)
    targets: dict[str, tuple[str, list[int]]] = {}
    for key, shape in model.items():
        if not key.endswith(".weight") or len(shape) != 2:
            continue
        name = key.removesuffix(".weight")
        # One output row block per step. The loader applies an adapter to the block they all share.
        expected = [shape[0] // heads, shape[1]] if name == "final_layer.video_out" else shape
        for alias in (name, f"diffusion_model.{name}", "lora_unet_" + name.replace(".", "_")):
            targets[alias] = (name, expected)

    placed: set[str] = set()
    used: set[str] = set()
    for key in sorted(tensors):
        pair = next((pair for pair in LORA_PAIRS if key.endswith(pair[0])), None)
        if pair is None or key in used:
            continue
        root = key.removesuffix(pair[0])
        if root not in targets:
            raise ValueError(f"H3 Image has no layer for this adapter's {root}.")
        name, expected = targets[root]
        down, up = tensors[key], tensors.get(root + pair[1], [])
        if len(down) != 2 or len(up) != 2 or down[0] <= 0 or up[1] != down[0]:
            raise ValueError(f"This adapter has a missing or broken weight pair for {root}.")
        if [up[0], down[1]] != expected:
            raise ValueError(
                f"This adapter's {root} is {[up[0], down[1]]}. H3 Image needs {expected}."
            )
        if name in placed:
            raise ValueError(f"This adapter changes {name} twice.")
        placed.add(name)
        used |= {key, root + pair[1]}
        if tensors.get(root + ".alpha") in ([], [1]):
            used.add(root + ".alpha")
    if left := sorted(tensors.keys() - used):
        raise ValueError(f"H3 Image can't use this adapter's {left[0]}.")
    if not placed:
        raise ValueError("This adapter has no LoRA weights for H3 Image.")


def stage_inputs(
    spec: dict[str, Any], assets: Any, root: Path, cache: Path | None = None
) -> list[str]:
    """Verify and stage the adapters and the optional edit PNG or compiled visual RefPack."""
    if assets is None:
        assets = {}
    if not isinstance(assets, dict):
        raise ValueError("Expected an assets object.")

    kind = spec["source_kind"]
    source_name = spec["source_name"]
    names = spec["adapters"]
    if set(assets) != {*names, *([] if kind == "text" else [source_name])}:
        raise ValueError("Supply exactly the input assets named by the H3 Image graph.")
    if not assets:
        return []

    cache = cache or root / "assets"
    cache.mkdir(parents=True, exist_ok=True)
    needed = _adapter_downloads(names, assets)
    if kind != "text":
        needed |= _source_downloads(kind, source_name, assets[source_name])

    for old in cache.iterdir():
        if old.name not in needed and old.is_file():
            old.unlink()

    with ThreadPoolExecutor(max_workers=4) as pool:
        files = dict(
            zip(
                needed,
                pool.map(lambda entry: worker.download(entry, cache), needed.values()),
                strict=True,
            )
        )

    for name in names:
        target = root / "models/loras" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.hardlink_to(files[Path(name).stem])
    if kind == "text":
        return []
    return _place_source(spec, assets[source_name], files, root)


def _source_downloads(kind: str, source_name: str, asset: Any) -> dict[str, dict[str, Any]]:
    if not isinstance(asset, dict):
        raise ValueError("Invalid H3 Image asset entry.")
    digest = asset.get("sha256")
    if (
        not isinstance(digest, str)
        or not SHA256_RE.fullmatch(digest)
        or Path(source_name).name.split(".")[0] != digest
    ):
        raise ValueError("Invalid H3 Image input digest.")

    needed: dict[str, dict[str, Any]] = {}

    if kind == "edit":
        if "layout" in asset or "sources" in asset:
            raise ValueError("An H3 Image edit picture cannot carry a RefPack layout.")
        if ("data" in asset) == ("url" in asset):
            raise ValueError("Provide inline PNG data or a pinned HTTPS URL for the edit picture.")
        if "url" in asset:
            size = asset.get("bytes")
            if type(size) is not int or size <= 0:
                raise ValueError("Pinned edit picture requires a positive byte count.")
            needed[digest] = asset
    else:
        if "layout" in asset:
            sources = asset.get("sources")
            layout = asset.get("layout")
            if not isinstance(sources, dict) or not isinstance(layout, dict):
                raise ValueError("Compiled RefPack requires layout and sources.")
            parts = layout.get("parts")
            if not isinstance(parts, dict) or not parts:
                raise ValueError("Compiled RefPack layout has no parts.")
            if {p["digest"] for p in parts.values()} != set(sources.keys()):
                raise ValueError("Supply exactly the RefPack source builds used by the scene.")
            for key, source in sources.items():
                if not isinstance(source, dict) or source.get("sha256") != key:
                    raise ValueError("Wrong RefPack source digest.")
                needed[key] = source
        elif ("data" in asset) == ("url" in asset):
            raise ValueError("Provide a RefPack layout, inline data, or a pinned HTTPS URL.")
        elif "url" in asset:
            size = asset.get("bytes")
            if type(size) is not int or size <= 0:
                raise ValueError("Pinned RefPack requires a positive byte count.")
            needed[digest] = asset
    return needed


def _place_source(
    spec: dict[str, Any], asset: dict[str, Any], files: dict[str, Path], root: Path
) -> list[str]:
    kind = spec["source_kind"]
    source_name = spec["source_name"]
    digest = asset["sha256"]
    relative = (
        Path("input") / source_name
        if kind == "edit"
        else Path("models/refpacks/references") / source_name
    )
    target = root / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    if "layout" in asset:
        worker.assemble(asset["layout"], files, target)
        worker.verify(target, digest, asset.get("bytes"))
    elif "data" in asset:
        raw = base64.b64decode(asset["data"], validate=True)
        target.write_bytes(raw)
        worker.verify(target, digest, asset.get("bytes"))
    else:
        target.hardlink_to(files[digest])

    if kind == "edit":
        check_png_dimensions(target, spec["width"], spec["height"], label="Original edit picture")
        return []
    return [digest]


def render(spec: dict[str, Any], root: Path, *, deadline: float) -> list[Path]:
    """Run one isolated ComfyUI process and verify all 1 or 4 PNGs in SaveImage order."""
    if time.monotonic() >= deadline:
        raise RuntimeError("Staging exhausted the still time limit.")
    graph = spec["graph"]
    prefix = spec["prefix"]
    width = spec["width"]
    height = spec["height"]
    expected_count = len(spec["seeds"])

    with worker.comfy(root) as child:
        if time.monotonic() >= deadline:
            raise RuntimeError("Worker start exhausted the still time limit.")
        submitted = worker.api("/prompt", {"prompt": graph})
        prompt_id = submitted["prompt_id"]
        if submitted.get("node_errors"):
            raise RuntimeError("Comfy rejected an H3 Image node.")
        while child.poll() is None and time.monotonic() < deadline:
            result = worker.api(f"/history/{prompt_id}").get(prompt_id)
            if result:
                if result["status"]["status_str"] != "success":
                    errors = [
                        row[1]
                        for row in result["status"].get("messages", [])
                        if row[0] == "execution_error"
                    ]
                    node = errors[-1] if errors else {}
                    raise RuntimeError(
                        f"Comfy failed to render H3 Image at {node.get('node_type')}: "
                        f"{str(node.get('exception_message', ''))[:480]}"
                    )
                images = result.get("outputs", {}).get(OUTPUT_NODE, {}).get("images", [])
                if len(images) != expected_count:
                    raise RuntimeError(
                        f"Expected {expected_count} H3 Image PNG(s), got {len(images)}."
                    )
                output_root = (root / "output").resolve()
                seen_names: set[str] = set()
                paths: list[Path] = []
                for image in images:
                    name = image.get("filename", "")
                    if (
                        image.get("type") != "output"
                        or not name.startswith(prefix + "_")
                        or not name.endswith(".png")
                        or name in seen_names
                    ):
                        raise RuntimeError("Invalid H3 Image output listing.")
                    seen_names.add(name)
                    subfolder = image.get("subfolder", "")
                    path = (output_root / subfolder / name).resolve()
                    if (
                        not path.is_relative_to(output_root)
                        or not path.is_file()
                        or not path.stat().st_size
                    ):
                        raise RuntimeError("Invalid H3 Image output file.")
                    check_png_dimensions(path, width, height, label=f"Rendered {name}")
                    paths.append(path)
                return paths
            time.sleep(1)
        raise RuntimeError("Comfy stopped or timed out before delivering the stills.")


def stream_stills(paths: list[Path]) -> Iterator[dict[str, Any]]:
    """Stream all 1 or 4 PNGs in SaveImage/seed order using render_serverless's chunk format."""
    files: list[dict[str, Any]] = []
    for path in paths:
        size = path.stat().st_size
        digest = hashlib.sha256()
        with path.open("rb") as file:
            for index, chunk in enumerate(iter(lambda: file.read(worker.CHUNK), b"")):
                digest.update(chunk)
                yield {
                    "path": path.name,
                    "chunk": index,
                    "chunks": (size + worker.CHUNK - 1) // worker.CHUNK,
                    "data": base64.b64encode(chunk).decode("ascii"),
                }
        files.append({"path": path.name, "size": size, "sha256": digest.hexdigest()})
    yield {"files": files}


def handler(job: dict[str, Any], *, cache: Path | None = None) -> Iterator[dict[str, Any]]:
    started = time.monotonic()
    deadline = started + int(os.environ["RENDER_TIMEOUT_SECONDS"])
    payload = job["input"]
    if not isinstance(payload, dict) or "graph" not in payload:
        raise ValueError("Expected an H3 Image job input with a graph.")
    spec = validate_graph(payload["graph"])
    with tempfile.TemporaryDirectory(prefix="still-") as scratch:
        root = Path(scratch)
        with ThreadPoolExecutor(max_workers=1) as pool:
            linked = pool.submit(link_models, snapshot(), root / "models", cache)
            bundles = stage_inputs(spec, payload.get("assets", {}), root, cache)
            linked.result()
        for name in spec["adapters"]:
            check_adapter(
                root / "models/loras" / name, root / "models/diffusion_models" / CHECKPOINT
            )
        staged = time.monotonic()
        if cache is not None:
            yield {"phase": "rendering", "bundles": bundles}
        paths = render(spec, root, deadline=deadline)
        rendered = time.monotonic()
        yield from stream_stills(paths)
        yield {
            "stats": {
                "stage_s": staged - started,
                "render_s": rendered - staged,
                "stream_s": time.monotonic() - rendered,
            }
        }


def self_check() -> None:
    """Offline contract check for Docker build (--check): zero GPU or network needed."""
    prefix = "still-00000000-0000-4000-8000-000000000001"
    digest = "a" * 64
    text_g = build_graph(
        prompt="A quiet studio.",
        width=768,
        height=1344,
        seeds=[42],
        source_kind="text",
        source_name=None,
        prefix=prefix,
    )
    assert validate_graph(text_g)["source_kind"] == "text"
    edit_g = build_graph(
        prompt="Warm lamp light.",
        width=1024,
        height=1024,
        seeds=[7],
        source_kind="edit",
        source_name=f"{digest}.png",
        prefix=prefix,
    )
    assert validate_graph(edit_g)["source_kind"] == "edit"
    ref_g = build_graph(
        prompt="Standing by the rain-wet window.",
        width=768,
        height=1344,
        seeds=[1, 2, 3, 4],
        source_kind="references",
        source_name=f"conceptstudio/{digest}.references.safetensors",
        prefix=prefix,
    )
    assert len(validate_graph(ref_g)["seeds"]) == 4

    adapter_g = build_graph(
        prompt="Standing by the rain-wet window.",
        width=768,
        height=1344,
        seeds=[1],
        source_kind="text",
        source_name=None,
        prefix=prefix,
        adapters=[(f"conceptstudio/{digest}.safetensors", 0.8)],
    )
    assert validate_graph(adapter_g)["adapters"] == [f"conceptstudio/{digest}.safetensors"]

    # Reject arbitrary node injection and wrong sampler parameters.
    tampered = json.loads(json.dumps(text_g))
    tampered["extra"] = {"class_type": "SaveImage", "inputs": {}}
    try:
        validate_graph(tampered)
    except ValueError:
        pass
    else:
        raise AssertionError("Tampered graph was not rejected.")

    bad_steps = json.loads(json.dumps(text_g))
    bad_steps["sample0"]["inputs"]["steps"] = 20
    try:
        validate_graph(bad_steps)
    except ValueError:
        pass
    else:
        raise AssertionError("Non-6-step graph was not rejected.")


def main(check: bool = False) -> int:
    import runpod  # ty: ignore  # Installed in the dedicated worker venv.

    if check:
        self_check()
        print("Still worker ready", runpod.__version__)
    else:
        with tempfile.TemporaryDirectory(prefix="hub-") as cache_dir:

            def serve(job: dict[str, Any]):
                yield {"phase": "staging"}
                yield from handler(job, cache=Path(cache_dir))

            runpod.serverless.start({"handler": serve, "return_aggregate_stream": False})
    return 0


if __name__ == "__main__":
    assert args is not None
    sys.exit(main(check=args.check))
