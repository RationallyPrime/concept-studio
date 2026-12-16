"""One app-frozen LTX text clip on an isolated RunPod queue. No runtime weight downloads."""

from __future__ import annotations

import argparse
import hashlib
import json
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


def recipe() -> dict:
    """Project the bundled graph from SaveVideo just as the app does for a text-only take."""
    # JSONEncoder emits integral doubles (including the fixed CFG) as JSON integers.
    template = json.loads(
        TEMPLATE.read_text(),
        parse_float=lambda s: int(float(s)) if float(s).is_integer() else float(s),
    )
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


def validate(payload: dict) -> dict:
    if set(payload) != {"graph", "assets"} or payload["assets"] != {}:
        raise ValueError("This endpoint supports only LTX text clips without inputs.")
    graph = payload["graph"]
    expected = recipe()
    if not isinstance(graph, dict) or set(graph) != set(expected):
        raise ValueError("Expected the LTX text-only graph.")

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
        if not 32 <= pixels <= 3104 or pixels % 32:
            raise ValueError("Invalid LTX base canvas.")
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
    return graph


def inventory() -> tuple[Path, dict[str, str]]:
    pins = set()
    files: dict[str, str] = {}
    for row in WEIGHTS.read_text().splitlines():
        if not row.startswith("ltx|"):
            continue
        _, name, digest, url = row.split("|")
        repo, location = url.split("/resolve/", 1)
        revision, remote = location.split("/", 1)
        if (
            not re.fullmatch("[0-9a-f]{40}", revision)
            or not worker.SHA256.fullmatch(digest)
            or remote != name
            or Path(name).is_absolute()
            or ".." in Path(name).parts
            or name in files
        ):
            raise ValueError("Invalid LTX inventory.")
        pins.add((repo, revision))
        files[name] = digest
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


def link_weights(root: Path, deadline: float) -> None:
    snapshot, files = inventory()
    for name, digest in files.items():
        source = snapshot / name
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


def check_movie(movie: Path, root: Path, graph: dict, deadline: float) -> str | None:
    prefix = graph["71"]["inputs"]["filename_prefix"]
    relative = movie.relative_to((root / "output").resolve()).as_posix()
    if not re.fullmatch(re.escape(prefix) + r"_\d+_?\.mp4", relative):
        raise ValueError("Unexpected LTX take filename.")
    try:
        return probe_movie(movie, graph["video"]["inputs"], deadline)
    except (
        OSError,
        subprocess.SubprocessError,
        ValueError,
        KeyError,
        TypeError,
        ZeroDivisionError,
    ):
        return "Could not verify the LTX movie. Check the picture and sound before using this take."


def probe_movie(movie: Path, size: dict, deadline: float) -> str | None:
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
    if (
        len(videos) != 1
        or len(audio) != 1
        or int(videos[0]["nb_frames"]) != size["length"]
        or Fraction(videos[0]["avg_frame_rate"]) != 24
        or videos[0]["width"] != size["width"] * 2
        or videos[0]["height"] != size["height"] * 2
        or not native <= Fraction(audio[0]["duration"]) <= picture + Fraction(1, 24)
    ):
        return "The LTX picture or sound differs from the requested take. Review before use."
    return None


def handler(job: dict) -> Iterator[dict]:
    start = time.monotonic()
    deadline = start + int(os.environ["RENDER_TIMEOUT_SECONDS"])
    graph = validate(job["input"])
    yield {"phase": "staging"}
    with tempfile.TemporaryDirectory(prefix="ltx-") as scratch:
        root = Path(scratch)
        link_weights(root, deadline)
        staged = time.monotonic()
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
        assert recipe()["71"]["class_type"] == "SaveVideo"
        print("LTX text worker ready", runpod.__version__)
    else:
        runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
