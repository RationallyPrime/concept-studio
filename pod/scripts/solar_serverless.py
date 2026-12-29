"""Render the clean Blockout pass using the pinned SolarRenderer pair."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.request import urlopen

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()

import render_serverless as worker

UPSTREAM = "fa8e6f18695552c9d9a999996b7d44db2cf11d69"
SILENCE = "h3_silence_153_158_170.safetensors"
SILENCE_SHA = "e3be621209aee7a7833bdc17316c15522cf3bbd222f9185c44fced9c756ae331"
PINS = {
    "fused-int8": (
        "c6ad4b0985e0ff6b24738ef57a5fa3c8c88846c7",
        "98c1703eff57801b1e519330accb764f0246a13ef24ce4fd041387f1615b20d5",
    ),
    "fused-nvfp4": (
        "2dc31b923c05d36e53a3ec5ae9b98406a9d04a06",
        "c50777292064de4c57aa2e8439a9d724cf66735e65cd5e17ea8353922c682a9b",
    ),
    "short": (
        "6f7b3a178cfd1d45e64401ea6fbda2e44af88335",
        "d9771a7ec93e510a54752fe0fd44dfe52b2976b11e6823c66353e84ba21cd450",
    ),
    "long": (
        "a8f89e7954d275de90505f6a54689909818ffebb",
        "0efcbb5bead8b0e8185cfc7c37914afce3ad69980cde2fdb2eb1dbbdeeefeecc",
    ),
}


def models(mode: str, root: Path, *, native=False) -> None:
    revision, digest = PINS[mode]
    release = "short-" + mode if mode.startswith("fused-") else mode + "-int8"
    cache = worker.CACHE / f"models--RationallyPrime--h3-solar-{release}" / "snapshots" / revision
    raw = (cache / "inventory.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError("Unexpected SolarRenderer inventory.")
    for item in json.loads(raw):
        name = item["path"]
        worker.link_weight(cache / name, root / "models" / name, item["sha256"], item["bytes"])
    silence = root / SILENCE if native else worker.COMFY / "custom_nodes" / "assets" / SILENCE
    if not silence.exists():
        silence.parent.mkdir(exist_ok=True)
        with urlopen(
            f"https://raw.githubusercontent.com/Enderfga/SolarRenderer/{UPSTREAM}/assets/{SILENCE}",
            timeout=25,
        ) as response:
            data = response.read(102857)
        if hashlib.sha256(data).hexdigest() != SILENCE_SHA:
            raise ValueError("Wrong silence reference.")
        silence.write_bytes(data)
    worker.verify(silence, SILENCE_SHA)


def graph_for(spec: dict, mode: str, styled: bool) -> dict:
    if (
        set(spec) != {"width", "height", "frames", "seed", "summary", "description"}
        or mode not in PINS
    ):
        raise ValueError("Expected a SolarRenderer shot.")
    width, height, count, seed = (spec[k] for k in ("width", "height", "frames", "seed"))
    if not all(type(x) is int for x in (width, height, count, seed)) or not 0 <= seed < 2**63:
        raise ValueError("Invalid shot dimensions or seed.")
    if (width, height) not in {
        (1344, 768),
        (768, 1344),
        (896, 512),
        (512, 896),
        (1120, 640),
        (640, 1120),
    }:
        raise ValueError("Unsupported canvas.")
    if count % 17 != 5 or not 22 <= count <= (1450 if mode == "long" else 158):
        raise ValueError("Use the shot's exact 17n + 5 frame count.")
    if not all(
        isinstance(spec[k], str) and spec[k].strip() and len(spec[k]) <= 12000
        for k in ("description", "summary")
    ):
        raise ValueError("Supply the shot and description.")
    graph: dict = {}

    def node(key, kind, **inputs):
        graph[key] = {"class_type": kind, "inputs": inputs}
        return [key, 0]

    prefix = "solarrenderer_causal_" if mode == "long" else "solarrenderer_"
    fused = mode.removeprefix("fused-") if mode.startswith("fused-") else None
    model = node(
        "unet",
        "UNETLoader",
        unet_name=f"solar_{fused}.safetensors"
        if fused
        else "minimax_h3_ref2va_pruned_int8_convrot.safetensors",
        weight_dtype="default",
    )
    for name in () if fused else ("4step", "control"):
        model = node(
            name,
            "SolarRendererLoraLoader",
            model=model,
            lora_name=prefix + name + "_lora.safetensors",
            strength=1.0,
        )
    clip = node(
        "clip",
        "CLIPLoader",
        clip_name="qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
        type="minimax",
        device="default",
    )
    vae = node("vae", "VAELoader", vae_name="minimax_h3_video_vae_fp16.safetensors")
    video = node("video", "LoadVideo", file="structure.mp4")
    structure = node("frames", "GetVideoComponents", video=video)
    prompt = node(
        "prompt",
        "SolarRendererPrompt",
        structure_type="scene_graybox",
        with_first_frame=styled,
        summary=spec["summary"],
        detailed_description=spec["description"],
        soundscape="N/A",
    )
    first = {"first_frame": node("look", "LoadImage", image="first.png")} if styled else {}
    positive = node(
        "cond",
        "SolarRendererConditioning",
        structure=structure,
        vae=vae,
        clip=clip,
        prompt=prompt,
        width=width,
        height=height,
        length=count,
        **first,
    )
    latent = ["cond", 1]
    if mode == "long":
        out = node(
            "sample",
            "SolarRendererCausalSampler",
            model=model,
            positive=positive,
            latent=latent,
            seed=seed,
            cache="auto",
        )
    else:
        fast = node("fast", "SolarRendererFastAttention", model=model, backend="auto")
        silent = node("silent", "SolarRendererModel", model=fast, seed=seed)
        guider = node("guider", "BasicGuider", model=silent, conditioning=positive)
        out = node(
            "sample",
            "SamplerCustomAdvanced",
            latent_image=latent,
            guider=guider,
            noise=node("noise", "RandomNoise", noise_seed=seed),
            sampler=node("lcm", "KSamplerSelect", sampler_name="lcm"),
            sigmas=node("sigmas", "SolarRendererSigmas", steps=4),
        )
    split = node("split", "LTXVSeparateAVLatent", av_latent=out)
    images = (
        node(
            "decode",
            "VAEDecodeTiled",
            samples=split,
            vae=vae,
            tile_size=512,
            overlap=64,
            temporal_size=64,
            temporal_overlap=8,
        )
        if mode == "long"
        else node("decode", "VAEDecode", samples=split, vae=vae)
    )
    node("71", "StudioSolarOutput", images=images, frames=count)
    return graph


def stage(payload: dict, root: Path, mode: str) -> dict:
    assets = payload["assets"]
    if set(assets) not in ({"structure.mp4"}, {"structure.mp4", "first.png"}):
        raise ValueError("Expected the clean structure and optional approved look.")
    spec = payload["graph"]
    graph = graph_for(spec, mode, "first.png" in assets)
    folder = root / "input"
    folder.mkdir()
    for name, item in assets.items():
        path = folder / name
        if (
            type(item.get("bytes")) is not int
            or not 0 < item["bytes"] <= 256 * 1024**2
            or not worker.SHA256.fullmatch(item["sha256"])
        ):
            raise ValueError("Invalid media receipt.")
        if "data" in item:
            path.write_bytes(base64.b64decode(item["data"], validate=True))
        else:
            worker.fetch(item, path)
        worker.verify(path, item["sha256"], item["bytes"])
        raw = subprocess.check_output(
            [
                "ffprobe",
                "-v",
                "error",
                "-protocol_whitelist",
                "file",
                "-show_streams",
                "-of",
                "json",
                str(path),
            ],
            timeout=20,
        )
        streams = json.loads(raw)["streams"]
        video = streams[0]
        if (
            len(streams) != 1
            or video["codec_type"] != "video"
            or (video["width"], video["height"]) != (spec["width"], spec["height"])
        ):
            raise ValueError("Match the blocking and look to the shot canvas. Supply picture only.")
        if name == "structure.mp4" and (
            video["avg_frame_rate"] != "24/1" or int(video.get("nb_frames", 0)) != spec["frames"]
        ):
            raise ValueError("Blocking must match the full shot at 24 fps.")
        if name == "first.png" and video["codec_name"] != "png":
            raise ValueError("The approved look must be PNG.")
    return graph


@contextmanager
def measure_gpu(root: Path):
    """Read device usage across the subprocess, including allocations outside PyTorch."""
    result: dict[str, int] = {}
    binary = shutil.which("nvidia-smi")
    if not binary:
        yield result
        return
    with (
        (root / "memory.csv").open("w+") as samples,
        subprocess.Popen(
            [binary, "--query-gpu=memory.used", "--format=csv,noheader,nounits", "-lms", "200"],
            stdout=samples,
            stderr=subprocess.DEVNULL,
        ) as monitor,
    ):
        try:
            yield result
        finally:
            monitor.terminate()
            monitor.wait(timeout=5)
            samples.seek(0)
            values = [int(row) for row in samples if row.strip().isdigit()]
            if values:
                result.update(peak_device_mib=max(values), device_samples=len(values))


def handler(job: dict):
    mode = os.environ["SOLAR_MODE"]
    started = time.monotonic()
    yield {"phase": "staging"}
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        graph = stage(job["input"], root, mode)
        models(mode, root)
        staged = time.monotonic()
        yield {"phase": "rendering"}
        with measure_gpu(root) as memory:
            movie = worker.render(
                graph, root, deadline=started + int(os.environ["RENDER_TIMEOUT_SECONDS"])
            )
        rendered = time.monotonic()
        yield from worker.stream(movie)
        yield {
            "stats": dict(
                json.loads((movie.parent / "gpu.json").read_bytes()),
                **memory,
                stage_s=staged - started,
                render_s=rendered - staged,
                stream_s=time.monotonic() - rendered,
            )
        }


if __name__ == "__main__":
    import runpod  # ty: ignore

    if not args.check:
        runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
