"""Render, repair or finish one frozen Concept Studio take. See app/docs/SERVERLESS-RENDER.md."""

from __future__ import annotations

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


def link_models(cache: Path, models: Path, required: Path) -> None:
    """Resolve the exact mounted snapshot, including on a variant-specific endpoint."""
    if not (cache / "inventory.json").is_file():
        raise ValueError(f"Missing render cache inventory at {cache}. Check the model reference.")
    inventory = (cache / "inventory.json").read_bytes()
    pin = os.getenv("RENDER_INVENTORY_SHA256")
    if pin and hashlib.sha256(inventory).hexdigest() != pin:
        raise ValueError("Mounted inventory differs from the release.")
    for entry in json.loads(inventory):
        name = Path(entry["path"])
        if name.is_absolute() or ".." in name.parts or name.suffix != ".safetensors":
            raise ValueError("Invalid model path in cache inventory.")
        if required.parent == Path("frame_interpolation") and name != required:
            continue
        if name.parent == Path("diffusion_models") and name != required:
            continue
        source = cache / name
        if not source.is_file() or source.stat().st_size != entry["bytes"]:
            raise ValueError(f"Missing or incomplete cached model {name}.")
        # RunPod mounts flat files from an immutable revision. A second full read of these
        # weights cost 249 s on Blackwell. Trust that mount only with the release inventory.
        # Still check LFS addresses when present and hash unpinned flat copies.
        blob = source.resolve()
        if blob.parent.name == "blobs" and SHA256.fullmatch(blob.name):
            if blob.name != entry["sha256"]:
                raise ValueError(f"Cached model digest mismatch for {name}.")
        elif not pin or cache != snapshot():
            with source.open("rb") as file:
                if hashlib.file_digest(file, "sha256").hexdigest() != entry["sha256"]:
                    raise ValueError(f"Cached model digest mismatch for {name}.")
        target = models / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.symlink_to(source)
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


def check_graph(graph: dict, template: dict) -> Path | None:
    if graph["71"]["class_type"] in POST:
        try:
            return check_post(graph, template)
        except (KeyError, TypeError) as error:
            raise ValueError("Incomplete repair or finishing graph.") from error
    allowed = template["base"] | template["optional"]
    for key, node in graph.items():
        if key not in allowed or node["class_type"] != allowed[key]["class_type"]:
            raise ValueError(f"Unexpected render node {key}.")
    if {"81", "86", "87", "111", "112", "127"} & graph.keys():
        raise ValueError("Send only the app's generate-only graph with prepared prompts.")
    if (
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
    operation = graph["71"]["class_type"]
    if operation in POST:

        def stage(key, field, extension):
            name = graph[key]["inputs"][field]
            if not isinstance(name, str) or not re.fullmatch(
                r"[0-9a-f]{64}\.(" + extension + ")", name
            ):
                raise ValueError(f"Expected a digest-named {field} file.")
            paths[name] = Path("input") / name

        stage("10" if operation == "StudioSaveRepair" else "71", "source", "mov|mp4")
        if "11" in graph:
            stage("11", "image", "png")
        if operation == "StudioRepairDialogue":
            stage("71", "audio", "wav")
        return paths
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
        if graph["71"]["class_type"] in POST:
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
def comfy(root: Path, *, cpu: bool = False):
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


def render(graph: dict, root: Path) -> Path:
    with comfy(root) as child:
        submitted = api("/prompt", {"prompt": graph})
        prompt_id = submitted["prompt_id"]
        if submitted.get("node_errors"):
            raise RuntimeError("Comfy rejected a take node.")
        deadline = time.monotonic() + int(os.getenv("RENDER_TIMEOUT_SECONDS", "3300"))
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
                key, extension = (
                    ("files", ".mov") if graph["71"]["class_type"] in POST else ("images", ".mp4")
                )
                movies = result["outputs"].get("71", {}).get(key, [])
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


def stream(movie: Path) -> Iterator[dict[str, Any]]:
    size = movie.stat().st_size
    digest = hashlib.sha256()
    with movie.open("rb") as file:
        for index, chunk in enumerate(iter(lambda: file.read(CHUNK), b"")):
            digest.update(chunk)
            yield {
                "path": movie.name,
                "chunk": index,
                "chunks": (size + CHUNK - 1) // CHUNK,
                "data": base64.b64encode(chunk).decode("ascii"),
            }
    yield {"files": [{"path": movie.name, "size": size, "sha256": digest.hexdigest()}]}


def handler(job: dict, *, cache: Path | None = None) -> Iterator[dict[str, Any]]:
    started = time.monotonic()
    payload = job["input"]
    graph = payload["graph"]
    required = check_graph(graph, json.loads(GRAPH.read_text()))
    with tempfile.TemporaryDirectory(prefix="take-") as scratch:
        root = Path(scratch)
        with ThreadPoolExecutor(max_workers=1) as pool:
            linked = (
                pool.submit(link_models, snapshot(), root / "models", required)
                if required
                else None
            )
            stage_inputs(graph, payload.get("assets", {}), root, cache)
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
        movie = render(graph, root)
        rendered = time.monotonic()
        yield from stream(movie)
        yield {
            "stats": {
                "stage_s": staged - started,
                "render_s": rendered - staged,
                "stream_s": time.monotonic() - rendered,
            }
        }


if __name__ == "__main__":
    import runpod  # ty: ignore  # Installed in the dedicated worker venv.

    if sys.argv[1:] == ["--check"]:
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
