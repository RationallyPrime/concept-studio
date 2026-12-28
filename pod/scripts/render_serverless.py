"""Render, repair or finish one frozen Concept Studio take. See app/docs/SERVERLESS-RENDER.md."""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from copy import deepcopy
from pathlib import Path
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen

REPO = "RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned"
REVISION = "0c6f0875b0e6e9535ebcf179513de4e827a370ea"
CACHE = Path("/runpod-volume/huggingface-cache/hub")
COMFY = Path("/opt/ComfyUI")
PYTHON = "/opt/render-venv/bin/python"
GRAPH = Path("/opt/render/fixed-graph.json")
CHUNK = 512 * 1024
SERVER = "http://127.0.0.1:8188"
SHA256 = re.compile("[0-9a-f]{64}")
POST = {
    "StudioSaveRepair",
    "StudioRepairDialogue",
    "StudioUpscalePlacement",
    "StudioInterpolatePlacement",
}


def snapshot() -> Path:
    revision = os.getenv("RENDER_REVISION", REVISION)
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("RENDER_REVISION must be a Hub commit SHA.")
    return CACHE / ("models--" + REPO.replace("/", "--")) / "snapshots" / revision


def link_weight(source: Path, target: Path, digest: str, size: int | None = None) -> None:
    """Link a release-pinned mount without reading model bytes on paid GPU time."""
    if (
        not source.is_file()
        or not (length := source.stat().st_size)
        or (size is not None and length != size)
    ):
        raise ValueError(f"Missing or incomplete cached model {target.name}.")
    blob = source.resolve()
    if blob.parent.name == "blobs" and blob.name != digest:
        raise ValueError(f"Cached model digest mismatch for {target.name}.")
    target.parent.mkdir(parents=True, exist_ok=True)
    target.symlink_to(source)


def link_models(cache: Path, models: Path, required: Path) -> None:
    """Resolve the exact mounted snapshot, including on a variant-specific endpoint."""
    if not (cache / "inventory.json").is_file():
        raise ValueError(f"Missing render cache inventory at {cache}. Check the model reference.")
    inventory = (cache / "inventory.json").read_bytes()
    pin = os.getenv("RENDER_INVENTORY_SHA256")
    if not pin or cache != snapshot() or hashlib.sha256(inventory).hexdigest() != pin:
        raise ValueError("Mounted inventory differs from the release.")
    for entry in json.loads(inventory):
        name = Path(entry["path"])
        if name.is_absolute() or ".." in name.parts or name.suffix != ".safetensors":
            raise ValueError("Invalid model path in cache inventory.")
        if required.parent == Path("frame_interpolation") and name != required:
            continue
        if name.parent == Path("diffusion_models") and name != required:
            continue
        link_weight(cache / name, models / name, entry["sha256"], entry["bytes"])
    if not (models / required).is_file():
        raise ValueError("The selected model is absent from this endpoint's cache.")


def check_post(graph: dict, template: dict) -> Path | None:
    """Check TakeRepair / SceneFinish wiring and return the mounted model this operation needs."""
    operation = graph["71"]["class_type"]
    result = graph["71"]["inputs"]
    required = None

    def interval(first, end, *, inclusive=False):
        if (
            type(first) is not int
            or type(end) is not int
            or not 0 <= first <= end
            or (first == end and not inclusive)
        ):
            raise ValueError("Invalid repair interval.")

    if operation == "StudioSaveRepair":
        repair = template["repair"]
        expected = deepcopy(repair["graph"])
        # Like TakeRepair on the Mac, bind all three loaders to the bundled model station.
        settings = template["base"]["41"]["inputs"]
        for key in ("1", "2", "3"):
            fields = expected[key]["inputs"]
            expected[key]["inputs"] = {field: settings[name] for field, name in fields.items()}
        required = Path("diffusion_models") / settings["unet_name"]
        window = graph["20"]["inputs"]
        prompt = graph["21"]["inputs"]["prompt"]
        seed = graph["30"]["inputs"]["seed"]
        interval(window["frame_start"], window["frame_end"], inclusive=True)
        if not isinstance(prompt, str) or not prompt.strip() or type(seed) is not int or seed < 0:
            raise ValueError("Expected a repair prompt and nonnegative seed.")
        expected["10"]["inputs"]["source"] = graph["10"]["inputs"]["source"]
        expected["20"]["inputs"].update(
            frame_start=window["frame_start"], frame_end=window["frame_end"]
        )
        expected["21"]["inputs"]["prompt"] = prompt
        expected["30"]["inputs"]["seed"] = seed
        if "11" in graph:
            expected["11"]["inputs"]["image"] = graph["11"]["inputs"]["image"]
            if "mask_sha256" in window:
                mask_digest = window["mask_sha256"]
                if not isinstance(mask_digest, str) or not SHA256.fullmatch(mask_digest):
                    raise ValueError("Invalid moving mask digest.")
                expected["20"]["inputs"]["mask_sha256"] = mask_digest
        else:
            del expected["11"], expected["20"]["inputs"]["mask"]
            expected["30"]["inputs"]["denoise"] = repair["span_denoise"]
    else:
        inputs = {"source": result["source"]}
        if operation == "StudioRepairDialogue":
            first, end = result["first_frame"], result["end_frame"]
            interval(first, end)
            inputs.update(audio=result["audio"], first_frame=first, end_frame=end)
        elif operation == "StudioUpscalePlacement":
            inputs["scale"] = 2
        elif operation == "StudioInterpolatePlacement":
            model = template["base"]["140"]["inputs"]["interpolation.model"]
            required = Path("frame_interpolation") / model
            inputs.update(model_name=model, multiplier=2)
        expected = {"71": {"class_type": operation, "inputs": inputs}}
    if graph != expected:
        raise ValueError("Expected the app's fixed repair or finishing graph.")
    return required


def refinement_name(graph: dict) -> str:
    """Use a digest-named scratch run, so MMH3Run opens exactly the staged source."""
    run = graph["15"]["inputs"]
    name = run["run_name"]
    if not re.fullmatch(r"[a-f0-9]{64}\.h3latent", name) or any(
        run.get(k) for k in ("project", "scene", "shot", "run_number", "draft", "next_free")
    ):
        raise ValueError("Expected the retained latent as an unnumbered scratch run.")
    return name


# Shared by a generation and its refinement. The run and output sockets are rewired separately.
LATENT_ENGINE = {"18", "27", "41", "49", "50", "52", "155", "192", "206", "215:205", "300"}


def check_refinement(graph: dict, template: dict) -> None:
    refinement_name(graph)
    if graph.keys() - LATENT_ENGINE - {"15", "81", "140"}:
        raise ValueError("Refinement cannot generate another take.")
    # Match the app's enhance-only endpoints. The model comes from the final attention
    # or guidance node, never directly from the checkpoint or the preview branch.
    output = template["base"]["81"]["inputs"] | {
        "run": ["15", 0],
        "model": ["52" if "52" in graph else "300", 0],
        "if_exists": "error",
    }
    options = {
        key: value
        for key, value in template["base"]["140"]["inputs"].items()
        if not key.startswith(("pixel_upscale.", "interpolation.", "hdr."))
    }
    options.update(refine=True, pixel_upscale="off", interpolation="off", hdr="off")
    denoise = graph["49"]["inputs"]["preset.refine_denoise"]
    if (
        graph["81"]["inputs"] != output
        or graph["140"]["inputs"] != options
        or graph["140"]["inputs"]["refine"] is not True
        or type(denoise) not in (int, float)
        or not 0 < denoise <= 1
    ):
        raise ValueError("Expected only the standard H3 latent upscale and refinement pass.")


def latent_files(manifest: dict, graph: dict) -> list[str]:
    """Only a single ClipLoops take and its actual guide frames belong in the transfer."""
    (key,) = manifest["clips"]
    if not re.fullmatch(r"[1-9][0-9]{0,3}", key):
        raise ValueError("Expected one saved H3 take.")
    record = manifest["clips"][key]
    take = record["take"]
    stem = f"shot_{int(key):04d}"
    packs = [
        choice.removeprefix("refpack: ")
        for slot, choice in sorted(graph["192"]["inputs"].items())
        if slot.startswith("item_") and choice != "(none)"
    ]
    if (
        record["video"] != stem + ".mp4"
        or record["latent"] != stem + ".safetensors"
        or take["refpack_sets"] != list(dict.fromkeys(packs))
        or take["references"]
        or record.get("enhancements")
        or record.get("end_frame")
    ):
        raise ValueError("The saved H3 take and its reference files do not match the request.")
    names = [record["latent"]]
    frames = [(record.get("first_frame"), stem + "_first.png")]
    frames.extend(
        (beat.get("end_frame"), f"{stem}_beat{n}_end.png")
        for n, beat in enumerate(take["beats"], 1)
    )
    for name, expected in frames:
        if name is not None:
            if name != expected:
                raise ValueError("Unexpected saved guide filename.")
            names.append(expected)
    return names


def latent_source(graph: dict, movie_digest: str) -> dict:
    if not SHA256.fullmatch(movie_digest):
        raise ValueError("Missing source movie digest.")
    # Retain wiring as well as values. Keeping the same adapter rows is insufficient
    # if another node skips their loader. Guides are restored from the archive instead.
    engine = {key: node["inputs"] for key, node in graph.items() if key in LATENT_ENGINE}
    engine["15"] = {key: graph["15"]["inputs"][key] for key in ("seed", "seed_from_run", "crf")}
    if "71" in graph:
        engine["192"] = {
            key: value
            for key, value in engine["192"].items()
            if key not in ("start_frame", "end_frame") and not key.startswith("picture_")
        }
    return {"movie": movie_digest, "engine": engine}


def retain_latent(movie: Path, graph: dict) -> Path:
    manifest = json.loads((movie.parent / "manifest.json").read_bytes())
    names = latent_files(manifest, graph)
    if movie.stem != Path(names[0]).stem:
        raise ValueError("The saved latent belongs to another take.")
    with movie.open("rb") as file:
        source = latent_source(graph, hashlib.file_digest(file, "sha256").hexdigest())
    target = movie.parent / "source.h3latent"
    with zipfile.ZipFile(target, "x", compression=zipfile.ZIP_STORED) as archive:
        archive.writestr("receipt.json", json.dumps({"source": source, "manifest": manifest}))
        for name in names:
            archive.write(movie.parent / name, name)
    return target


def refinement_source(source: dict, without_speed: bool) -> dict:
    """Only the requested speed change may differ from the retained engine."""
    if not without_speed:
        return source
    result = deepcopy(source)
    speed = result["engine"]["49"]
    if speed.get("preset.lora", "None") in ("", "None") or not speed.get("preset.strength"):
        raise ValueError("The original take has no active speed adapter.")
    speed.update(
        {
            "preset": "Custom",
            "preset.lora": "None",
            "preset.sigmas": "",
            "preset.refine_steps": 8,
            "preset.refine_sampler": "euler",
            "preset.refine_scheduler": "simple",
            "preset.refine_denoise": 0.25,
        }
    )
    return result


def restore_latent(
    root: Path, graph: dict, movie_digest: str, *, without_speed: bool = False
) -> None:
    name = refinement_name(graph)
    directory = root / "output" / "MMH3_sequences" / name
    with zipfile.ZipFile(root / "input" / name) as archive:
        if (
            any(z.compress_type != zipfile.ZIP_STORED for z in archive.infolist())
            or archive.getinfo("receipt.json").file_size > 8 * 1024 * 1024
        ):
            raise ValueError("Invalid retained latent archive.")
        receipt = json.loads(archive.read("receipt.json"))
        expected = refinement_source(receipt["source"], without_speed)
        if expected != latent_source(graph, movie_digest):
            raise ValueError(
                "The source movie or its H3 engine settings changed before refinement."
            )
        manifest = receipt["manifest"]
        names = latent_files(manifest, graph)
        if sorted(archive.namelist()) != sorted(["receipt.json", *names]):
            raise ValueError("Incorrect set of saved latent inputs.")
        directory.mkdir(parents=True)
        for filename in names:
            with archive.open(filename) as src, (directory / filename).open("xb") as dst:
                shutil.copyfileobj(src, dst)
        (directory / "manifest.json").write_text(json.dumps(manifest))


def is_post(graph: dict) -> bool:
    return "71" in graph and graph["71"]["class_type"] in POST


GUIDE_MEDIA = {
    "anchor-still": ("LoadImage", "image", "png|jpe?g|webp"),
    "anchor-motion": ("LoadVideo", "file", "mp4"),
    "anchor-sound": ("LoadAudio", "audio", "wav"),
}


def check_timed_guide(graph: dict) -> None:
    """Match ShotAnchor.connect. ClipLoops checks the decoded frame and sample counts."""
    take = graph.get("71", {}).get("inputs", {})
    still = "anchor-still" in graph
    motion = "anchor-motion" in graph
    sound = "anchor-sound" in graph
    fields = {"anchor_images", "anchor_audio", "anchor_frame", "anchor_frames"}
    if not (still or motion or sound or "anchor-frames" in graph or fields.intersection(take)):
        return
    images = "anchor-still" if still else "anchor-frames" if motion else None
    if (
        "81" in graph
        or (still and motion)
        or not (images or sound)
        or motion != ("anchor-frames" in graph)
        or (motion and graph["anchor-frames"]["inputs"] != {"video": ["anchor-motion", 0]})
        or take.get("anchor_images") != ([images, 0] if images else None)
        or take.get("anchor_audio") != (["anchor-sound", 0] if sound else None)
    ):
        raise ValueError("Unexpected timed guide wiring.")
    # Studio writes the exact duration of the single beat, overriding frames_per_shot.
    beats = json.loads(graph["35"]["inputs"]["shots_json"])
    if graph["27"]["inputs"]["shot_count"] != 1 or len(beats) != 1:
        raise ValueError("A timed guide requires a single H3 window.")
    frames = round(beats[0]["seconds"] * 24)
    start, length = take.get("anchor_frame"), take.get("anchor_frames")
    if (
        type(start) is not int
        or type(length) is not int
        or not 0 < start < frames - 1
        or not 0 < length <= frames - start
        or (motion and length % 17 != 5)
        or (still and length != 1)
        or (images and "90" in graph and start + length == frames)
    ):
        raise ValueError("Invalid timed guide span.")


def check_graph(graph: dict, template: dict) -> Path | None:
    if is_post(graph):
        try:
            return check_post(graph, template)
        except (KeyError, TypeError) as error:
            raise ValueError("Incomplete repair or finishing graph.") from error
    allowed = template["base"] | template["optional"]
    allowed.update({key: {"class_type": kind} for key, (kind, _, _) in GUIDE_MEDIA.items()})
    allowed["anchor-frames"] = {"class_type": "GetVideoComponents"}
    for key, node in graph.items():
        if key not in allowed or node["class_type"] != allowed[key]["class_type"]:
            raise ValueError(f"Unexpected render node {key}.")
    if {"86", "87", "111", "112", "127"} & graph.keys():
        raise ValueError("Send only the app's generate-only graph with prepared prompts.")
    check_timed_guide(graph)
    if "81" in graph:
        check_refinement(graph, template)
    elif (
        graph["71"]["inputs"]["action"] != "generate"
        or graph["27"]["inputs"]["continuity"] != "one take"
    ):
        raise ValueError("Expected one new take.")
    if graph["15"]["inputs"]["validate_only"]:
        raise ValueError("A validation graph produces no movie.")
    name = graph["41"]["inputs"]["unet_name"]
    if Path(name).name != name or not name.endswith(".safetensors"):
        raise ValueError("Invalid checkpoint name.")
    if name == template["base"]["41"]["inputs"]["unet_name"] and any(
        value != "(none)"
        for key, value in graph["192"]["inputs"].items()
        if key.startswith("item_")
    ):
        raise ValueError("A take with a RefPack requires the Ref2VA checkpoint.")
    return Path("diffusion_models") / name


def inputs_for(graph: dict) -> dict[str, Path]:
    """The graph already carries the same staged names and strengths as on a pod."""
    paths = {}
    if "81" in graph:
        name = refinement_name(graph)
        paths[name] = Path("input") / name

    def stage(key, field, extension):
        name = graph[key]["inputs"].get(field)
        if not isinstance(name, str) or not re.fullmatch(
            r"[0-9a-f]{64}\.(" + extension + ")", name
        ):
            raise ValueError(f"Expected a digest-named {field} file.")
        paths[name] = Path("input") / name

    if is_post(graph):
        operation = graph["71"]["class_type"]
        stage("10" if operation == "StudioSaveRepair" else "71", "source", "mov|mp4")
        if "11" in graph:
            stage("11", "image", "png")
        if operation == "StudioRepairDialogue":
            stage("71", "audio", "wav")
        return paths
    for key, (_, field, extension) in GUIDE_MEDIA.items():
        if key in graph:
            stage(key, field, extension)
    for key in ("88", "90", "92", "94", "96", "98", "100"):
        if key in graph:
            name = graph[key]["inputs"]["video" if key == "100" else "image"]
            if not re.fullmatch(r"[0-9a-f]{64}\.(png|jpe?g|webp|mov|mp4)", name, re.I):
                raise ValueError("Expected a staged image or control clip filename.")
            paths[name] = Path("input") / name
    for row in graph["155"]["inputs"]["loras"]["__value__"]:
        if row.get("active"):
            name = row["name"]
            if not re.fullmatch(r"conceptstudio/[0-9a-f]{64}\.safetensors", name):
                raise ValueError("Expected a staged adapter name.")
            paths[name] = Path("models/loras") / name
    for key, choice in graph["192"]["inputs"].items():
        if key.startswith("item_") and choice != "(none)":
            if not re.fullmatch(
                r"refpack: conceptstudio/[0-9a-f]{64}\.references\.safetensors", choice
            ):
                raise ValueError("Expected a staged RefPack name.")
            name = choice.removeprefix("refpack: ")
            paths[name] = Path("models/refpacks/references") / name
    return paths


def fetch(asset: dict, destination: Path) -> None:
    """A Hub commit URL or a short-lived signed GET on the operator's storage host."""
    url = asset["url"]
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.port:
        raise ValueError("Expected an HTTPS asset URL.")
    request = Request(url)
    if parsed.hostname == "huggingface.co":
        if not re.fullmatch(r"/(?:datasets/)?[\w.-]+/[\w.-]+/resolve/[0-9a-f]{40}/.+", parsed.path):
            raise ValueError("Pin the Hub asset to its commit.")
        if token := os.getenv("HF_TOKEN"):
            request.add_unredirected_header("Authorization", f"Bearer {token}")
    elif parsed.hostname != os.getenv("RENDER_ASSET_HOST"):
        raise ValueError("Configure RENDER_ASSET_HOST for signed object URLs.")
    try:
        with urlopen(request, timeout=90) as response, destination.open("xb") as out:
            shutil.copyfileobj(response, out, length=1024 * 1024)
    except URLError:
        raise ValueError("Could not read the frozen input. Check access and URL expiry.") from None


def verify(path: Path, digest: str, size: int | None = None) -> None:
    with path.open("rb") as file:
        if (size is not None and path.stat().st_size != size) or hashlib.file_digest(
            file, "sha256"
        ).hexdigest() != digest:
            raise ValueError(f"Digest mismatch for {path.name}.")


def read_header(file):
    length = int.from_bytes(file.read(8), "little")
    if not 0 < length <= 100_000_000:
        raise ValueError("Invalid safetensors header size.")
    return json.loads(file.read(length)), length + 8


def assemble(layout: dict, sources: dict[str, Path], target: Path) -> None:
    """Copy tensor payloads in the Mac's exact order, preserving its serialized header."""
    header = base64.b64decode(layout["header"], validate=True)
    spec, start = read_header(io.BytesIO(header))
    spec.pop("__metadata__")
    if start != len(header) or spec.keys() != layout["parts"].keys():
        raise ValueError("Scene header and tensor map disagree.")
    with ExitStack() as stack, target.open("xb") as out:
        out.write(header)
        opened = {}
        for name, tensor in sorted(spec.items(), key=lambda row: row[1]["data_offsets"][0]):
            part = layout["parts"][name]
            digest = part["digest"]
            if digest not in opened:
                file = stack.enter_context(sources[digest].open("rb"))
                opened[digest] = (file, *read_header(file))
            file, tensors, offset = opened[digest]
            origin = tensors[part["key"]]
            left, right = origin["data_offsets"]
            begin, end = tensor["data_offsets"]
            if (
                left < 0
                or right <= left
                or begin != out.tell() - start
                or end - begin != right - left
                or origin["dtype"] != tensor["dtype"]
                or origin["shape"] != tensor["shape"]
            ):
                raise ValueError("Scene tensor does not match the selected build.")
            file.seek(offset + left)
            remaining = right - left
            while remaining:
                chunk = file.read(min(remaining, 1024 * 1024))
                if not chunk:
                    raise ValueError("Truncated RefPack tensor.")
                out.write(chunk)
                remaining -= len(chunk)


def download(asset: dict, cache: Path) -> Path:
    digest = asset["sha256"]
    if not SHA256.fullmatch(digest):
        raise ValueError("Invalid Hub digest.")
    file = cache / digest
    if not file.exists():
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            staged = Path(tmp) / digest
            fetch(asset, staged)
            verify(staged, digest, asset.get("bytes"))
            staged.replace(file)
    else:
        verify(file, digest, asset.get("bytes"))
    return file


_PNG_CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
_PNG_DEPTHS = {
    0: {1, 2, 4, 8, 16},
    2: {8, 16},
    3: {1, 2, 4, 8},
    4: {8, 16},
    6: {8, 16},
}


def _verify_png_frame_data(
    payload: bytes,
    width: int,
    height: int,
    bit_depth: int,
    color_type: int,
    interlace: int,
) -> None:
    if not payload:
        raise ValueError("Missing moving mask PNG frame data.")
    channels = _PNG_CHANNELS[color_type]
    try:
        if interlace == 0:
            row_bytes = (width * bit_depth * channels + 7) // 8
            expected_raw = height * (1 + row_bytes)
            decompressor = zlib.decompressobj()
            raw = decompressor.decompress(payload, expected_raw + 1)
            if decompressor.unconsumed_tail:
                raise ValueError("Invalid moving mask PNG frame payload size.")
            raw += decompressor.flush()
            if not decompressor.eof or len(raw) != expected_raw:
                raise ValueError("Invalid moving mask PNG frame payload size.")
        else:
            decompressor = zlib.decompressobj()
            raw = decompressor.decompress(payload) + decompressor.flush()
            if not decompressor.eof or not raw:
                raise ValueError("Invalid interlaced moving mask PNG frame payload.")
    except zlib.error as exc:
        raise ValueError("Corrupt moving mask PNG frame payload.") from exc


def verify_moving_mask_png(path: Path, expected_frames: int) -> None:
    """Verify a staged moving mask is an intact PNG/APNG carrying every repair frame before Comfy starts."""
    if expected_frames < 1:
        raise ValueError("Invalid moving mask frame count.")
    data = path.read_bytes()
    if len(data) < 33 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Expected an animated PNG moving mask.")
    pos = 8
    width = height = bit_depth = color_type = interlace = 0
    saw_ihdr = saw_idat = idat_closed = saw_iend = False
    default_image_buf = bytearray()
    default_image_is_frame0 = False
    actl_frames: int | None = None
    fctl_count = 0
    expected_seq = 0
    current_frame_dims: tuple[int, int] | None = None
    current_frame_buf: bytearray | None = None
    current_frame_uses_idat = False

    def finalize_frame() -> None:
        nonlocal current_frame_dims, current_frame_buf, current_frame_uses_idat
        if current_frame_dims is None:
            return
        fw, fh = current_frame_dims
        _verify_png_frame_data(
            bytes(current_frame_buf or b""), fw, fh, bit_depth, color_type, interlace
        )
        current_frame_dims = None
        current_frame_buf = None
        current_frame_uses_idat = False

    while pos < len(data):
        if pos + 12 > len(data):
            raise ValueError("Truncated moving mask PNG.")
        length = int.from_bytes(data[pos : pos + 4], "big")
        chunk_type = data[pos + 4 : pos + 8]
        payload_start = pos + 8
        payload_end = payload_start + length
        crc_end = payload_end + 4
        if crc_end > len(data):
            raise ValueError("Truncated moving mask PNG chunk.")
        chunk_data = data[payload_start:payload_end]
        expected_crc = int.from_bytes(data[payload_end:crc_end], "big")
        if (zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF) != expected_crc:
            raise ValueError("Corrupt moving mask PNG chunk.")
        if not saw_ihdr and chunk_type != b"IHDR":
            raise ValueError("Invalid moving mask PNG header order.")
        if chunk_type == b"IHDR":
            if length != 13 or saw_ihdr:
                raise ValueError("Invalid moving mask PNG header.")
            width = int.from_bytes(chunk_data[0:4], "big")
            height = int.from_bytes(chunk_data[4:8], "big")
            bit_depth, color_type, compression, filter_method, interlace = chunk_data[8:13]
            if width <= 0 or height <= 0 or width % 32 or height % 32:
                raise ValueError("Moving mask dimensions must be positive multiples of 32.")
            if (
                color_type not in _PNG_DEPTHS
                or bit_depth not in _PNG_DEPTHS[color_type]
                or compression != 0
                or filter_method != 0
                or interlace not in (0, 1)
            ):
                raise ValueError("Unsupported moving mask PNG header parameters.")
            saw_ihdr = True
        elif chunk_type == b"acTL":
            if length != 8 or actl_frames is not None or saw_idat or fctl_count:
                raise ValueError("Invalid animated PNG moving mask header.")
            actl_frames = int.from_bytes(chunk_data[0:4], "big")
            if actl_frames < 1:
                raise ValueError("Invalid animated PNG moving mask frame count.")
        elif chunk_type == b"fcTL":
            if actl_frames is None or length != 26:
                raise ValueError("Invalid animated PNG moving mask frame control.")
            if saw_idat:
                idat_closed = True
            finalize_frame()
            seq = int.from_bytes(chunk_data[0:4], "big")
            if seq != expected_seq:
                raise ValueError("Out-of-order animated PNG moving mask frame control.")
            expected_seq += 1
            fw = int.from_bytes(chunk_data[4:8], "big")
            fh = int.from_bytes(chunk_data[8:12], "big")
            x_off = int.from_bytes(chunk_data[12:16], "big")
            y_off = int.from_bytes(chunk_data[16:20], "big")
            dispose_op, blend_op = chunk_data[24], chunk_data[25]
            if (
                fw <= 0
                or fh <= 0
                or x_off + fw > width
                or y_off + fh > height
                or dispose_op > 2
                or blend_op > 1
            ):
                raise ValueError("Invalid animated PNG moving mask frame bounds.")
            if not saw_idat:
                if fctl_count != 0:
                    raise ValueError("Duplicate animated PNG frame control before IDAT.")
                default_image_is_frame0 = True
                current_frame_uses_idat = True
            else:
                current_frame_uses_idat = False
            fctl_count += 1
            current_frame_dims = (fw, fh)
            current_frame_buf = bytearray()
        elif chunk_type == b"IDAT":
            if idat_closed or (
                actl_frames is not None
                and (current_frame_dims is None or not current_frame_uses_idat)
            ):
                raise ValueError("Out-of-order IDAT chunk in moving mask PNG.")
            saw_idat = True
            default_image_buf.extend(chunk_data)
            if current_frame_uses_idat and current_frame_buf is not None:
                current_frame_buf.extend(chunk_data)
        elif chunk_type == b"fdAT":
            if (
                actl_frames is None
                or not saw_idat
                or current_frame_dims is None
                or current_frame_uses_idat
                or length <= 4
            ):
                raise ValueError("Invalid animated PNG moving mask frame data.")
            idat_closed = True
            seq = int.from_bytes(chunk_data[0:4], "big")
            if seq != expected_seq:
                raise ValueError("Out-of-order animated PNG moving mask frame data.")
            expected_seq += 1
            assert current_frame_buf is not None
            current_frame_buf.extend(chunk_data[4:])
        elif chunk_type == b"IEND":
            if length != 0:
                raise ValueError("Invalid moving mask PNG trailer.")
            finalize_frame()
            saw_iend = True
            pos = crc_end
            break
        elif saw_idat:
            idat_closed = True
        pos = crc_end
    if not (saw_ihdr and saw_idat and saw_iend) or pos != len(data):
        raise ValueError("Incomplete moving mask PNG.")
    if not default_image_is_frame0:
        _verify_png_frame_data(
            bytes(default_image_buf), width, height, bit_depth, color_type, interlace
        )
    if actl_frames is None:
        if expected_frames != 1:
            raise ValueError(
                f"Expected a {expected_frames}-frame animated PNG moving mask; refusing static frame reuse."
            )
    elif actl_frames != expected_frames or fctl_count != expected_frames:
        raise ValueError(
            f"Expected {expected_frames} moving mask frames in animated PNG (found {actl_frames}/{fctl_count})."
        )


def stage_inputs(graph: dict, assets: dict, root: Path, cache: Path | None = None) -> None:
    paths = inputs_for(graph)
    if paths.keys() != assets.keys():
        raise ValueError("Supply exactly the files named by the take graph.")
    cache = cache or root / "assets"
    cache.mkdir(exist_ok=True)
    needed = {}
    for name, asset in assets.items():
        digest = asset["sha256"]
        if not SHA256.fullmatch(digest) or Path(name).name.split(".")[0] != digest:
            raise ValueError("Invalid frozen input digest.")
        if is_post(graph) or name.endswith(".h3latent"):
            size = asset.get("bytes")
            if ("data" in asset) == ("url" in asset) or (
                "url" in asset and (type(size) is not int or size <= 0)
            ):
                raise ValueError("Provide inline media or a pinned source with its byte count.")
        if "layout" in asset:
            if not name.endswith(".references.safetensors"):
                raise ValueError("Only a RefPack can have a scene layout.")
            parts = asset["layout"]["parts"].values()
            if {p["digest"] for p in parts} != set(asset["sources"]):
                raise ValueError("Supply exactly the packs used by the scene.")
            for key, source in asset["sources"].items():
                if source["sha256"] != key:
                    raise ValueError("Wrong RefPack source.")
                needed[key] = source
        elif "data" not in asset:
            needed[digest] = asset
    # Keep only the current job's verified inputs between invocations of this worker.
    for old in cache.iterdir():
        if old.name not in needed and old.is_file():
            old.unlink()
    with ThreadPoolExecutor(max_workers=4) as pool:
        files = dict(
            zip(
                needed, pool.map(lambda asset: download(asset, cache), needed.values()), strict=True
            )
        )
    for name, relative in paths.items():
        asset = assets[name]
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        if "layout" in asset:
            assemble(asset["layout"], files, path)
        elif "data" in asset:
            path.write_bytes(base64.b64decode(asset["data"], validate=True))
        else:
            path.hardlink_to(files[asset["sha256"]])
            continue
        verify(path, asset["sha256"], asset.get("bytes"))
    if (
        is_post(graph)
        and graph["71"]["class_type"] == "StudioSaveRepair"
        and "mask_sha256" in graph["20"]["inputs"]
    ):
        window = graph["20"]["inputs"]
        expected_frames = window["frame_end"] - window["frame_start"] + 1
        mask_path = root / "input" / graph["11"]["inputs"]["image"]
        verify_moving_mask_png(mask_path, expected_frames)


def api(route: str, body: dict | None = None) -> dict:
    request = Request(
        SERVER + route,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json"},
    )
    try:
        with urlopen(request, timeout=30) as response:
            return json.load(response)
    except HTTPError as error:
        raise RuntimeError(f"Comfy rejected {route} (HTTP {error.code}).") from None


@contextmanager
def comfy(root: Path, *, cpu: bool = False, refinement: bool = False, ltx_ic: bool = False):
    """One isolated Comfy process per take. Release its models before streaming."""
    # The pinned LoRA Manager defaults to basename lookup until its first UI scan.
    # Give its headless loader the job's own verified files as its working directory.
    adapters = root / "models/loras/conceptstudio"
    adapters.mkdir(parents=True, exist_ok=True)
    args = [PYTHON, str(COMFY / "main.py"), "--offline", "--listen", "127.0.0.1", "--port", "8188"]
    if cpu:
        args.append("--cpu")
    for name in ("models", "input", "output", "user", "temp"):
        (root / name).mkdir(exist_ok=True)
        args.extend([f"--{name}-directory", str(root / name)])
    env = {
        key: value for key, value in os.environ.items() if key not in {"HF_TOKEN", "RUNPOD_API_KEY"}
    }
    env["PATH"] = str(Path(PYTHON).parent) + os.pathsep + os.environ["PATH"]
    if refinement:
        # The pod and queue use the same runtime-only dependency. It is not in the image.
        subprocess.run(
            ["/opt/render/start-comfy.sh", "--runtime-packs-only"], env=env, check=True, timeout=120
        )
    if ltx_ic:
        # Optional LTX IC-LoRA nodes are fetched at runtime on demand; never baked into the image.
        subprocess.run(
            ["/opt/render/start-comfy.sh", "--ltx-runtime-packs-only"],
            env=env,
            check=True,
            timeout=120,
        )
    with subprocess.Popen(args, cwd=adapters, env=env) as child:
        try:
            deadline = time.monotonic() + 180
            while child.poll() is None and time.monotonic() < deadline:
                try:
                    api("/system_stats")
                    break
                except URLError:
                    time.sleep(0.5)
            else:
                raise RuntimeError("The local Comfy process did not start.")
            yield child
        finally:
            child.terminate()
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()


def render(graph: dict, root: Path, *, deadline: float) -> Path:
    if time.monotonic() >= deadline:
        raise RuntimeError("Staging exhausted the render time limit.")
    options: dict[str, Any] = {"refinement": "81" in graph}
    if "ic" in graph:
        options["ltx_ic"] = True
    with comfy(root, **options) as child:
        if time.monotonic() >= deadline:
            raise RuntimeError("Worker start exhausted the render time limit.")
        submitted = api("/prompt", {"prompt": graph})
        prompt_id = submitted["prompt_id"]
        if submitted.get("node_errors"):
            raise RuntimeError("Comfy rejected a take node.")
        while child.poll() is None and time.monotonic() < deadline:
            result = api(f"/history/{prompt_id}").get(prompt_id)
            if result:
                if result["status"]["status_str"] != "success":
                    errors = [
                        row[1]
                        for row in result["status"].get("messages", [])
                        if row[0] == "execution_error"
                    ]
                    node = errors[-1] if errors else {}
                    raise RuntimeError(
                        f"Comfy failed to render the take at {node.get('node_type')}: {str(node.get('exception_message', ''))[:480]}"
                    )
                key, extension = ("files", ".mov") if is_post(graph) else ("images", ".mp4")
                movies = result["outputs"].get("81" if "81" in graph else "71", {}).get(key, [])
                if len(movies) != 1 or movies[0].get("type") != "output":
                    raise RuntimeError("The take must deliver exactly one movie.")
                movie = movies[0]
                output = root / "output"
                path = (output / movie["subfolder"] / movie["filename"]).resolve()
                if (
                    not path.is_relative_to(output.resolve())
                    or path.suffix != extension
                    or not path.is_file()
                    or not path.stat().st_size
                ):
                    raise RuntimeError("Invalid take output.")
                return path
            time.sleep(1)
        raise RuntimeError("Comfy stopped or timed out before delivering the take.")


def stream(movie: Path, latent: Path | None = None) -> Iterator[dict[str, Any]]:
    files = []
    for path in [movie] if latent is None else [movie, latent]:
        size = path.stat().st_size
        digest = hashlib.sha256()
        with path.open("rb") as file:
            for index, chunk in enumerate(iter(lambda: file.read(CHUNK), b"")):
                digest.update(chunk)
                yield {
                    "path": path.name,
                    "chunk": index,
                    "chunks": (size + CHUNK - 1) // CHUNK,
                    "data": base64.b64encode(chunk).decode("ascii"),
                }
        files.append({"path": path.name, "size": size, "sha256": digest.hexdigest()})
    yield {"files": files}


def handler(job: dict, *, cache: Path | None = None) -> Iterator[dict[str, Any]]:
    started = time.monotonic()
    # The endpoint reserves the remainder for shutdown and streaming. Charge staging,
    # runtime pack preparation and Comfy startup against the same clock as sampling.
    deadline = started + int(os.environ["RENDER_TIMEOUT_SECONDS"])
    payload = job["input"]
    graph = payload["graph"]
    required = check_graph(graph, json.loads(GRAPH.read_text()))
    without_speed = payload.get("refine_without_speed", False)
    if type(without_speed) is not bool or (without_speed and "81" not in graph):
        raise ValueError("Only a retained-latent refinement can omit the speed adapter.")
    keep = payload.get("retain_latent", False)
    if type(keep) is not bool or (keep and (is_post(graph) or "81" in graph)):
        raise ValueError("Only a new H3 take can retain its original latent.")
    with tempfile.TemporaryDirectory(prefix="take-") as scratch:
        root = Path(scratch)
        with ThreadPoolExecutor(max_workers=1) as pool:
            linked = (
                pool.submit(link_models, snapshot(), root / "models", required)
                if required
                else None
            )
            stage_inputs(graph, payload.get("assets", {}), root, cache)
            if "81" in graph:
                restore_latent(root, graph, payload["parent_sha256"], without_speed=without_speed)
            if linked:
                linked.result()
        staged = time.monotonic()
        if cache is not None:
            yield {
                "phase": "rendering",
                "bundles": [
                    asset["sha256"]
                    for asset in payload.get("assets", {}).values()
                    if "layout" in asset
                ],
            }
        movie = render(graph, root, deadline=deadline)
        rendered = time.monotonic()
        yield from stream(movie, retain_latent(movie, graph) if keep else None)
        yield {
            "stats": {
                "stage_s": staged - started,
                "render_s": rendered - staged,
                "stream_s": time.monotonic() - rendered,
            }
        }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="render_serverless.py",
        description=__doc__,
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="verify the fixed graph template and runpod SDK without a GPU",
    )
    return parser


def main(argv: list[str]) -> int:
    if any(arg in ("-h", "--help") for arg in argv):
        build_parser().print_help()
        return 0
    import runpod  # ty: ignore  # Installed in the dedicated worker venv.

    if argv == ["--check"]:
        template = json.loads(GRAPH.read_text())
        assert template["base"]["71"]["class_type"] == "MMH3GenerateTakes"
        assert template["repair"]["graph"]["71"]["class_type"] == "StudioSaveRepair"
        print("Render worker ready", runpod.__version__)
    else:
        with tempfile.TemporaryDirectory(prefix="hub-") as cache_dir:

            def serve(job: dict):
                yield {"phase": "staging"}
                yield from handler(job, cache=Path(cache_dir))

            runpod.serverless.start({"handler": serve, "return_aggregate_stream": False})
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
